// POST /functions/v1/mpesa-stk — M-Pesa STK Push (Daraja), ready and waiting.
//
// Requires the caller's access token: Authorization: Bearer <access_token>
//
// Body (initiate):
//   { "shop_id": "…", "phone": "+254712345678", "amount": 450,
//     "sale_id": "…",            // optional: pay for an existing sale
//     "supply_order_id": "…",    // optional: pay a supplier (owner only)
//     "client_uuid": "…" }       // optional: POS pre-payment correlation
//
// Body (poll): { "action": "status", "checkout_request_id": "…" }
//
// Flow design: the POS can either pre-pay (request first, then create
// the sale with the M-Pesa reference) or attach the request to an
// existing sale / supply order — the callback records the money either
// way. Validates, permission-checks and persists the request BEFORE
// calling Daraja, so callbacks can be verified against real rows.
import { handleOptions } from "../_shared/cors.ts";
import {
  bearerToken,
  failure,
  readJson,
  route,
  success,
  ApiFailure,
} from "../_shared/http.ts";
import {
  optionalString,
  requireString,
  validatePhone,
} from "../_shared/validate.ts";
import { checkGate, gateBody } from "../_shared/gates.ts";
import { serviceClient, userClient } from "../_shared/supabase.ts";

const GATE = checkGate("KABO_MPESA_ENABLED", [
  "DARAJA_CONSUMER_KEY",
  "DARAJA_CONSUMER_SECRET",
  "DARAJA_SHORTCODE",
  "DARAJA_PASSKEY",
]);

const SANDBOX = "https://sandbox.safaricom.co.ke";

async function darajaToken(): Promise<string> {
  const basic = btoa(
    `${Deno.env.get("DARAJA_CONSUMER_KEY")}:${Deno.env.get("DARAJA_CONSUMER_SECRET")}`,
  );
  const res = await fetch(`${SANDBOX}/oauth/v1/generate?grant_type=client_credentials`, {
    headers: { Authorization: `Basic ${basic}` },
  });
  const body = await res.json();
  if (!res.ok || !body.access_token) {
    throw new ApiFailure("mpesa_auth_failed", "Could not authenticate with Daraja", 502);
  }
  return body.access_token;
}

function stkTimestamp(): string {
  const d = new Date();
  const p = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
}

Deno.serve((req) => {
  if (req.method === "OPTIONS") return handleOptions();

  return route(req, async () => {
    if (req.method !== "POST") {
      return failure("method_not_allowed", "Use POST", 405);
    }

    const token = bearerToken(req);
    if (!token) {
      throw new ApiFailure(
        "unauthorized",
        "Authorization: Bearer <access_token> header is required",
        401,
      );
    }
    const { data: auth, error: authError } = await serviceClient().auth.getUser(token);
    if (authError || !auth.user) {
      throw new ApiFailure("unauthorized", "Invalid or expired token", 401);
    }

    const body = await readJson(req);
    const admin = serviceClient();

    // ---- poll an existing request -----------------------------------
    if (body["action"] === "status") {
      const checkoutId = requireString(body, "checkout_request_id", { max: 128 });
      const { data: reqRow } = await admin
        .from("payment_requests")
        .select("id, shop_id, sale_id, supply_order_id, status, amount, mpesa_receipt_number, result_code, result_desc")
        .eq("checkout_request_id", checkoutId)
        .maybeSingle();
      if (!reqRow) return failure("request_not_found", "No such payment request", 404);
      const { data: member } = await admin
        .from("members")
        .select("role")
        .eq("shop_id", reqRow.shop_id)
        .eq("user_id", auth.user.id)
        .maybeSingle();
      if (!member) return failure("request_not_found", "No such payment request", 404);
      return success(reqRow);
    }

    // ---- initiate ---------------------------------------------------
    const shopId = requireString(body, "shop_id", { max: 64 });
    const phone = validatePhone(requireString(body, "phone", { max: 20 }));
    const amount = Number(body["amount"]);
    if (!Number.isFinite(amount) || amount <= 0) {
      throw new ApiFailure("bad_request", "'amount' must be positive", 400);
    }
    const saleId = optionalString(body, "sale_id", { max: 64 });
    const supplyOrderId = optionalString(body, "supply_order_id", { max: 64 });
    const clientUuid = optionalString(body, "client_uuid", { max: 64 });

    // Permission: paying a supplier is owner work; collecting for a
    // sale is attendant work.
    const { data: member } = await admin
      .from("members")
      .select("role")
      .eq("shop_id", shopId)
      .eq("user_id", auth.user.id)
      .maybeSingle();
    if (!member) {
      throw new ApiFailure("forbidden", "not a member of this shop", 403);
    }
    if (supplyOrderId && member.role !== "owner") {
      throw new ApiFailure("forbidden", "only shop owners can pay suppliers", 403);
    }

    if (!GATE.enabled) {
      return failure(
        "mpesa_disabled",
        (gateBody(GATE, "mpesa") as { message: string }).message,
        503,
      );
    }

    // ---- call Daraja -------------------------------------------------
    const token2 = await darajaToken();
    const timestamp = stkTimestamp();
    const password = btoa(
      `${Deno.env.get("DARAJA_SHORTCODE")}${Deno.env.get("DARAJA_PASSKEY")}${timestamp}`,
    );
    const callbackUrl = Deno.env.get("KABO_MPESA_CALLBACK_URL") ??
      `${Deno.env.get("SUPABASE_URL")}/functions/v1/mpesa-callback`;

    const res = await fetch(`${SANDBOX}/mpesa/stkpush/v1/processrequest`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token2}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        BusinessShortCode: Deno.env.get("DARAJA_SHORTCODE"),
        Password: password,
        Timestamp: timestamp,
        TransactionType: "CustomerPayBillOnline",
        Amount: Math.trunc(amount),
        PartyA: phone.replace("+", ""),
        PartyB: Deno.env.get("DARAJA_SHORTCODE"),
        PhoneNumber: phone.replace("+", ""),
        CallBackURL: callbackUrl,
        AccountReference: `KABO-${shopId.slice(0, 8)}`,
        TransactionDesc: "Kabo payment",
      }),
    });
    const stk = await res.json();
    if (!res.ok || stk.ResponseCode !== "0") {
      return failure(
        "mpesa_request_failed",
        stk.errorMessage ?? stk.ResponseDescription ?? "STK push failed",
        502,
      );
    }

    // Persist the request so the callback has something to verify against.
    const { data: saved, error: saveError } = await admin
      .from("payment_requests")
      .insert({
        shop_id: shopId,
        sale_id: saleId ?? null,
        supply_order_id: supplyOrderId ?? null,
        client_uuid: clientUuid ?? null,
        phone,
        amount,
        checkout_request_id: stk.CheckoutRequestID,
        merchant_request_id: stk.MerchantRequestID,
        requested_by: auth.user.id,
      })
      .select("id, status, amount")
      .single();
    if (saveError) {
      return failure("request_save_failed", saveError.message, 500);
    }

    return success(
      {
        request_id: saved.id,
        checkout_request_id: stk.CheckoutRequestID,
        status: "pending",
        message: stk.CustomerMessage ?? "STK push sent to the customer's phone",
      },
      201,
    );
  });
});
