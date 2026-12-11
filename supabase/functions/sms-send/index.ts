// POST /functions/v1/sms-send — SMS via Africa's Talking, ready and waiting.
//
// Requires the caller's access token: Authorization: Bearer <access_token>
//
// Body (free message):
//   { "shop_id": "…", "to": "+254712345678", "message": "…",
//     "purpose": "custom", "dry_run": true }
//
// Body (event message — the text is composed by the backend):
//   { "shop_id": "…", "event": "low_stock" | "daily_summary", "dry_run": true }
//
// dry_run works with NO credentials and returns the exact message and
// recipients that would be sent — so the flow is testable today. Real
// sends need the Africa's Talking credentials + KABO_SMS_ENABLED=true.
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
import { serviceClient } from "../_shared/supabase.ts";
import {
  composeDailySummary,
  composeLowStock,
  sendAndLog,
  type Composed,
} from "../_shared/messages.ts";

const GATE = checkGate("KABO_SMS_ENABLED", [
  "AFRICASTALKING_USERNAME",
  "AFRICASTALKING_API_KEY",
]);

Deno.serve((req) => {
  if (req.method === "OPTIONS") return handleOptions();

  return route(req, async () => {
    if (req.method !== "POST") {
      return failure("method_not_allowed", "Use POST", 405);
    }

    const token = bearerToken(req);
    if (!token) {
      throw new ApiFailure("unauthorized", "Authorization: Bearer <access_token> header is required", 401);
    }
    const { data: auth, error: authError } = await serviceClient().auth.getUser(token);
    if (authError || !auth.user) {
      throw new ApiFailure("unauthorized", "Invalid or expired token", 401);
    }

    const body = await readJson(req);
    const shopId = requireString(body, "shop_id", { max: 64 });
    const dryRun = body["dry_run"] === true;

    const { data: member } = await serviceClient()
      .from("members")
      .select("role")
      .eq("shop_id", shopId)
      .eq("user_id", auth.user.id)
      .maybeSingle();
    if (!member) throw new ApiFailure("forbidden", "not a member of this shop", 403);

    // ---- compose ----------------------------------------------------
    let messages: Composed[];
    const event = optionalString(body, "event", { max: 20 });
    if (event === "low_stock") {
      messages = await composeLowStock(shopId);
    } else if (event === "daily_summary") {
      messages = await composeDailySummary(shopId);
    } else {
      // Custom messages cost money per send — owner-only (role matrix).
      if (member.role !== "owner") {
        throw new ApiFailure(
          "forbidden",
          "only shop owners can send custom messages",
          403,
        );
      }
      const to = validatePhone(requireString(body, "to", { max: 20 }));
      const message = requireString(body, "message", { min: 1, max: 480 });
      messages = [
        { to, body: message, purpose: optionalString(body, "purpose", { max: 20 }) ?? "custom" },
      ];
    }

    if (messages.length === 0) {
      return success({ sent: 0, messages: [], note: "nothing to send" });
    }
    if (dryRun) {
      return success({ sent: 0, dry_run: true, messages });
    }

    // ---- gate and send ----------------------------------------------
    if (!GATE.enabled) {
      return failure(
        "sms_disabled",
        (gateBody(GATE, "sms") as { message: string }).message,
        503,
      );
    }

    const results = await sendAndLog(shopId, messages);
    return success({ sent: results.filter((r) => r.status === "sent").length, results });
  });
});
