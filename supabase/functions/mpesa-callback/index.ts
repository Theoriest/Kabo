// POST /functions/v1/mpesa-callback — Daraja result callback.
//
// Called by Safaricom, NOT by the app — deploy with --no-verify-jwt.
// Security model: never trust the callback body on its own.
//   * every update is matched against a pending payment_requests row
//     that we created when the STK push went out;
//   * the amount in the callback must match the requested amount;
//   * a reference can be recorded only once (idempotent);
//   * unknown or already-resolved requests are acknowledged without
//     changes (no error leaks to the provider).
import { handleOptions } from "../_shared/cors.ts";
import { failure, readJson, route, success } from "../_shared/http.ts";
import { serviceClient } from "../_shared/supabase.ts";

type CallbackItem = { Name?: string; Value?: string | number };

function pick(items: CallbackItem[], name: string): string | undefined {
  const item = items.find((i) => i.Name === name);
  return item?.Value === undefined ? undefined : String(item.Value);
}

Deno.serve((req) => {
  if (req.method === "OPTIONS") return handleOptions();

  return route(req, async () => {
    if (req.method !== "POST") {
      return failure("method_not_allowed", "Use POST", 405);
    }

    const body = await readJson(req);
    const stk = (body["Body"] as Record<string, unknown> | undefined)?.["stkCallback"] as
      | Record<string, unknown>
      | undefined;
    if (!stk) {
      return failure("bad_request", "Not a Daraja STK callback payload", 400);
    }

    const checkoutId = String(stk["CheckoutRequestID"] ?? "");
    const merchantId = String(stk["MerchantRequestID"] ?? "");
    const resultCode = Number(stk["ResultCode"] ?? -1);
    const resultDesc = String(stk["ResultDesc"] ?? "");

    const admin = serviceClient();
    const { data: pending } = await admin
      .from("payment_requests")
      .select("*")
      .eq("checkout_request_id", checkoutId)
      .maybeSingle();

    // Unknown request: acknowledge, change nothing.
    if (!pending) {
      console.warn("mpesa-callback: unknown checkout request", checkoutId);
      return success({ acknowledged: true, matched: false });
    }
    if (pending.status !== "pending") {
      return success({ acknowledged: true, matched: true, status: pending.status });
    }

    const items = ((stk["CallbackMetadata"] as Record<string, unknown> | undefined)?.["Item"] ??
      []) as CallbackItem[];
    const receipt = pick(items, "MpesaReceiptNumber");
    const amount = Number(pick(items, "Amount") ?? NaN);
    const payerPhone = pick(items, "PhoneNumber");

    // ---- failed / cancelled pushes ---------------------------------
    if (resultCode !== 0) {
      await admin
        .from("payment_requests")
        .update({ status: "failed", result_code: resultCode, result_desc: resultDesc })
        .eq("id", pending.id);
      return success({ acknowledged: true, matched: true, status: "failed" });
    }

    // ---- amount must match what was requested ---------------------
    if (!Number.isFinite(amount) || Math.abs(amount - Number(pending.amount)) > 0.01) {
      await admin
        .from("payment_requests")
        .update({
          status: "failed",
          result_code: -2,
          result_desc: `amount mismatch: requested ${pending.amount}, got ${amount}`,
        })
        .eq("id", pending.id);
      console.error("mpesa-callback: amount mismatch for", checkoutId);
      return success({ acknowledged: true, matched: true, status: "failed" });
    }

    // ---- record the money -----------------------------------------
    if (pending.sale_id) {
      // Paying off an existing sale: the payment row is written once.
      const { data: existing } = await admin
        .from("payments")
        .select("id")
        .eq("sale_id", pending.sale_id)
        .eq("reference", receipt ?? "")
        .maybeSingle();
      if (!existing) {
        await admin.from("payments").insert({
          sale_id: pending.sale_id,
          shop_id: pending.shop_id,
          method: "mpesa",
          amount: pending.amount,
          reference: receipt ?? null,
          payer_shop_id: null,
        });
      }
    } else if (pending.supply_order_id) {
      // Paying a supplier: reuse the owner-gated RPC (trusted caller).
      const { error: payError } = await admin.rpc("pay_supply_order", {
        p_order_id: pending.supply_order_id,
        p_amount: pending.amount,
        p_method: "mpesa",
        p_reference: receipt ?? null,
      });
      if (payError) {
        console.error("mpesa-callback: supply payment failed:", payError.message);
      }
    }
    // POS pre-payments (no target): the POS creates the sale with the
    // receipt reference once it sees status 'complete'.

    await admin
      .from("payment_requests")
      .update({
        status: "complete",
        result_code: 0,
        result_desc: resultDesc,
        mpesa_receipt_number: receipt ?? null,
        merchant_request_id: merchantId || null,
      })
      .eq("id", pending.id);

    console.log(
      "mpesa-callback: recorded",
      receipt,
      "for",
      pending.sale_id ?? pending.supply_order_id ?? `pre-payment ${pending.phone ?? payerPhone}`,
    );
    return success({ acknowledged: true, matched: true, status: "complete" });
  });
});
