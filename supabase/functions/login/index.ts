// POST /functions/v1/login — sign in to Kabo.
//
// Body (email + password — active today):
//   { "email": "...", "password": "..." }
//
// Body (phone + OTP — ready and waiting, gated by KABO_PHONE_AUTH_ENABLED):
//   { "phone": "+254712345678" }          -> request an OTP
//   { "phone": "+254712345678", "code": "123456" } -> verify and sign in
//
// Returns the session and the caller's profile (role, name).
import { handleOptions } from "../_shared/cors.ts";
import {
  failure,
  readJson,
  route,
  success,
  ApiFailure,
} from "../_shared/http.ts";
import {
  optionalString,
  requireString,
  validateEmail,
  validatePhone,
} from "../_shared/validate.ts";
import { anonClient, serviceClient } from "../_shared/supabase.ts";

function phoneAuthEnabled(): boolean {
  return (Deno.env.get("KABO_PHONE_AUTH_ENABLED") ?? "").toLowerCase() === "true";
}

async function profileFor(userId: string) {
  const { data } = await serviceClient()
    .from("profiles")
    .select("id, role, full_name, phone")
    .eq("id", userId)
    .maybeSingle();
  return data ?? null;
}

Deno.serve((req) => {
  if (req.method === "OPTIONS") return handleOptions();

  return route(req, async () => {
    if (req.method !== "POST") {
      return failure("method_not_allowed", "Use POST", 405);
    }

    const body = await readJson(req);
    const email = optionalString(body, "email", { max: 255 });
    const phoneRaw = optionalString(body, "phone", { max: 20 });
    const code = optionalString(body, "code", { max: 12 });
    const password = optionalString(body, "password", { max: 72 });

    // ---- Phone + OTP path (ready and waiting) --------------------------
    if (phoneRaw !== undefined) {
      if (!phoneAuthEnabled()) {
        return failure(
          "phone_auth_disabled",
          "Phone OTP login is built and ready, but the SMS channel is not " +
            "active yet. Set KABO_PHONE_AUTH_ENABLED=true and configure " +
            "Twilio in supabase/config.jsonc to switch it on.",
          503,
        );
      }
      const phone = validatePhone(phoneRaw);
      const auth = anonClient().auth;

      if (code === undefined) {
        // Step 1: request an OTP.
        const { error } = await auth.signInWithOtp({ phone });
        if (error) return failure("otp_send_failed", error.message, 400);
        return success({ phone, step: "verify", message: "OTP sent" });
      }

      // Step 2: verify the OTP and start a session.
      const { data, error } = await auth.verifyOtp({
        phone,
        token: code,
        type: "sms",
      });
      if (error || !data.session) {
        return failure("invalid_otp", error?.message ?? "Invalid OTP", 401);
      }
      const session = data.session;
      return success({
        user: {
          id: session.user.id,
          phone: session.user.phone ?? phone,
          role: session.user.user_metadata?.role ?? "attendant",
        },
        profile: await profileFor(session.user.id),
        session: {
          access_token: session.access_token,
          refresh_token: session.refresh_token,
          token_type: session.token_type,
          expires_in: session.expires_in,
          expires_at: session.expires_at,
        },
      });
    }

    // ---- Email + password path (active) --------------------------------
    if (email === undefined || password === undefined) {
      throw new ApiFailure(
        "bad_request",
        "Provide 'email' and 'password' (or 'phone' for OTP login)",
        400,
      );
    }

    const { data, error } = await anonClient().auth.signInWithPassword({
      email: validateEmail(email),
      password,
    });

    if (error || !data.session) {
      // Do not mask server-side failures as bad credentials — a 500 from
      // the auth service means "try again", not "wrong password".
      if (error && (error.status ?? 500) >= 500) {
        return failure(
          "auth_unavailable",
          "The auth service could not complete the sign-in. Try again.",
          503,
        );
      }
      return failure(
        "invalid_credentials",
        // Deliberately vague: do not reveal whether the email exists.
        "Email or password is incorrect",
        401,
      );
    }

    const session = data.session;
    return success({
      user: {
        id: session.user.id,
        email: session.user.email,
        role: session.user.user_metadata?.role ?? "attendant",
      },
      profile: await profileFor(session.user.id),
      session: {
        access_token: session.access_token,
        refresh_token: session.refresh_token,
        token_type: session.token_type,
        expires_in: session.expires_in,
        expires_at: session.expires_at,
      },
    });
  });
});
