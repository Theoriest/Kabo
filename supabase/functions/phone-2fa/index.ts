// POST /functions/v1/phone-2fa — phone OTP second factor (ready & waiting).
//
// Requires the caller's access token: Authorization: Bearer <access_token>
//
// Body: { "action": "...", ...params }
//   { "action": "status" }                             -> factors + AAL (always available)
//   { "action": "enroll",  "phone": "+254712345678" }  -> enrol phone factor, sends OTP
//   { "action": "challenge", "factor_id": "..." }      -> resend an OTP
//   { "action": "verify",  "factor_id": "...", "code": "123456",
//                          "challenge_id": "..."? }    -> verify OTP, raise AAL
//   { "action": "unenroll", "factor_id": "..." }       -> remove the factor
//
// STATUS IS LIVE NOW. The mutating actions are gated: they are fully
// implemented but return 503 until the SMS channel is switched on
// (Twilio credentials + KABO_PHONE_AUTH_ENABLED=true). See
// docs/auth-api.md for the activation checklist.
import { handleOptions } from "../_shared/cors.ts";
import {
  bearerToken,
  failure,
  readJson,
  route,
  success,
  ApiFailure,
} from "../_shared/http.ts";
import { optionalString, requireString, validatePhone } from "../_shared/validate.ts";
import { SUPABASE_URL, serviceClient } from "../_shared/supabase.ts";

const AUTH_API = `${SUPABASE_URL}/auth/v1`;

function phoneAuthEnabled(): boolean {
  return (Deno.env.get("KABO_PHONE_AUTH_ENABLED") ?? "").toLowerCase() === "true";
}

// The token has already been validated by auth.getUser; decoding its
// claims locally is safe and avoids an extra round trip.
function tokenClaims(token: string): Record<string, unknown> {
  const payload = token.split(".")[1] ?? "";
  const decoded = atob(payload.replace(/-/g, "+").replace(/_/g, "/"));
  return JSON.parse(decoded);
}

async function gotrue(
  path: string,
  token: string,
  init: { method: string; body?: unknown } = { method: "GET" },
): Promise<{ status: number; body: Record<string, unknown> }> {
  const res = await fetch(`${AUTH_API}${path}`, {
    method: init.method,
    headers: {
      apikey: Deno.env.get("SUPABASE_ANON_KEY") ?? "",
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: init.body === undefined ? undefined : JSON.stringify(init.body),
  });
  const text = await res.text();
  let body: Record<string, unknown> = {};
  try {
    body = text ? JSON.parse(text) : {};
  } catch {
    body = { message: text };
  }
  return { status: res.status, body };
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

    // Validate the token first; all actions act on this user.
    const { data, error } = await serviceClient().auth.getUser(token);
    if (error || !data.user) {
      throw new ApiFailure("unauthorized", "Invalid or expired token", 401);
    }

    const body = await readJson(req);
    const action = requireString(body, "action", { max: 20 });

    if (action === "status") {
      const factors = await gotrue("/factors", token);
      const claims = tokenClaims(token);
      return success({
        user_id: data.user.id,
        assurance_level: claims["aal"] ?? "aal1",
        factors: factors.body["factors"] ?? [],
        phone_2fa_ready: true,
        phone_2fa_active: phoneAuthEnabled(),
        note: phoneAuthEnabled()
          ? "Phone OTP 2FA is active."
          : "Implementation is ready and waiting. Activate with Twilio " +
            "credentials + KABO_PHONE_AUTH_ENABLED=true.",
      });
    }

    if (!phoneAuthEnabled()) {
      return failure(
        "phone_auth_disabled",
        "Phone OTP 2FA is built and ready, but the SMS channel is not " +
          "active yet. Set KABO_PHONE_AUTH_ENABLED=true and configure " +
          "Twilio in supabase/config.jsonc to switch it on.",
        503,
      );
    }

    switch (action) {
      case "enroll": {
        const phone = validatePhone(requireString(body, "phone", { max: 20 }));
        const res = await gotrue("/factors", token, {
          method: "POST",
          body: { factor_type: "phone", phone },
        });
        if (res.status >= 400) {
          return failure("enroll_failed", String(res.body["msg"] ?? res.body["message"] ?? "Enrol failed"), 400);
        }
        return success({ factor: res.body, message: "OTP sent to " + phone }, 201);
      }
      case "challenge": {
        const factorId = requireString(body, "factor_id", { max: 64 });
        const res = await gotrue(`/factors/${factorId}/challenge`, token, {
          method: "POST",
          body: {},
        });
        if (res.status >= 400) {
          return failure("challenge_failed", String(res.body["msg"] ?? "Challenge failed"), 400);
        }
        return success({ challenge: res.body, message: "OTP sent" });
      }
      case "verify": {
        const factorId = requireString(body, "factor_id", { max: 64 });
        const code = requireString(body, "code", { min: 4, max: 12 });
        const challengeId = optionalString(body, "challenge_id", { max: 64 });
        const res = await gotrue(`/factors/${factorId}/verify`, token, {
          method: "POST",
          body: { code, ...(challengeId ? { challenge_id: challengeId } : {}) },
        });
        if (res.status >= 400) {
          return failure("verify_failed", String(res.body["msg"] ?? "Invalid code"), 400);
        }
        return success({
          verified: true,
          // A successful verify returns a fresh session at the higher AAL.
          session: res.body,
        });
      }
      case "unenroll": {
        const factorId = requireString(body, "factor_id", { max: 64 });
        const res = await gotrue(`/factors/${factorId}`, token, {
          method: "DELETE",
        });
        if (res.status >= 400) {
          return failure("unenroll_failed", String(res.body["msg"] ?? "Unenrol failed"), 400);
        }
        return success({ unenrolled: true, factor_id: factorId });
      }
      default:
        throw new ApiFailure(
          "bad_request",
          "action must be one of: status, enroll, challenge, verify, unenroll",
          400,
        );
    }
  });
});
