// POST /functions/v1/daily-summary — end-of-day SMS summaries (cron-ready).
//
// Auth: either a user access token (member of the target shop) or the
// scheduler secret header  x-kabo-cron-secret: <KABO_CRON_SECRET>.
//
// Body: { "shop_id"?, "send"?: false }
//   - dry run (default): returns the exact summaries that would be sent
//     — works with no SMS credentials at all
//   - send: true requires the SMS channel (KABO_SMS_ENABLED + creds)
//
// Schedule this daily (e.g. 18:30 EAT) from the Supabase dashboard or
// crontab once deployed.
import { handleOptions } from "../_shared/cors.ts";
import {
  bearerToken,
  failure,
  readJson,
  route,
  success,
  ApiFailure,
} from "../_shared/http.ts";
import { optionalString } from "../_shared/validate.ts";
import { checkGate, gateBody } from "../_shared/gates.ts";
import { serviceClient } from "../_shared/supabase.ts";
import {
  composeDailySummary,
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

    const admin = serviceClient();
    const body = await readJson(req);
    const shopId = optionalString(body, "shop_id", { max: 64 });
    const send = body["send"] === true;

    // ---- authorisation: user JWT or scheduler secret ----------------
    const cronSecret = Deno.env.get("KABO_CRON_SECRET");
    const isCron =
      cronSecret !== undefined &&
      req.headers.get("x-kabo-cron-secret") === cronSecret;

    let userShopIds: string[] | null = null;
    if (!isCron) {
      const token = bearerToken(req);
      if (!token) {
        throw new ApiFailure(
          "unauthorized",
          "Provide a user token or the x-kabo-cron-secret header",
          401,
        );
      }
      const { data: auth, error: authError } = await admin.auth.getUser(token);
      if (authError || !auth.user) {
        throw new ApiFailure("unauthorized", "Invalid or expired token", 401);
      }
      const { data: memberships } = await admin
        .from("members")
        .select("shop_id")
        .eq("user_id", auth.user.id);
      userShopIds = (memberships ?? []).map((m) => m.shop_id);

      if (shopId) {
        if (!userShopIds.includes(shopId)) {
          throw new ApiFailure("forbidden", "not a member of this shop", 403);
        }
      } else if (userShopIds.length === 0) {
        return success({ summaries: [] });
      }
    }

    // ---- compose summaries ------------------------------------------
    // SECURITY: a user without shop_id sees only their own shops —
    // never the whole table (the cron secret sees everything).
    const targets: string[] = [];
    if (shopId) {
      targets.push(shopId);
    } else if (isCron) {
      const { data: shops } = await admin.from("shops").select("id");
      for (const s of shops ?? []) targets.push(s.id);
    } else {
      for (const id of userShopIds ?? []) targets.push(id);
    }

    const summaries: Array<{ shop_id: string; messages: Composed[] }> = [];
    for (const id of targets) {
      summaries.push({ shop_id: id, messages: await composeDailySummary(id) });
    }

    if (!send) {
      return success({ dry_run: true, summaries });
    }

    if (!GATE.enabled) {
      return failure(
        "sms_disabled",
        (gateBody(GATE, "sms") as { message: string }).message,
        503,
      );
    }

    const sent: Array<{ shop_id: string; results: unknown }> = [];
    for (const s of summaries) {
      if (s.messages.length) {
        sent.push({ shop_id: s.shop_id, results: await sendAndLog(s.shop_id, s.messages) });
      }
    }
    return success({ sent });
  });
});
