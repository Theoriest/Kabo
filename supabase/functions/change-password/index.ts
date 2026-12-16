// POST /functions/v1/change-password — rotate your own password.
//
// Requires Authorization: Bearer <access_token>.
// Body: { current_password, new_password }.
//
// Verifies the current password against Supabase Auth server-side,
// then updates via the admin API. This is the remediation hook for
// future breach checks: when a HaveIBeenPwned check flags a password,
// the client sends the user here.
//
// Note: changing the password does not revoke other sessions — the
// client should sign out other devices if that matters (documented in
// docs/auth-api.md).
import { handleOptions } from "../_shared/cors.ts";
import {
  ApiFailure,
  badRequest,
  bearerToken,
  failure,
  readJson,
  route,
  success,
} from "../_shared/http.ts";
import { requireString, validatePassword } from "../_shared/validate.ts";
import { anonClient, serviceClient } from "../_shared/supabase.ts";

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
    const { data: auth, error: authError } = await serviceClient().auth
      .getUser(token);
    if (authError || !auth.user) {
      throw new ApiFailure("unauthorized", "Invalid or expired token", 401);
    }

    const body = await readJson(req);
    const current = requireString(body, "current_password", {
      max: 72,
      min: 1,
    });
    const next = validatePassword(
      requireString(body, "new_password", { max: 72, min: 8 }),
    );
    if (next === current) {
      badRequest("'new_password' must differ from the current password");
    }
    if (!auth.user.email) {
      throw new ApiFailure(
        "unsupported",
        "Password change requires an email account",
        400,
      );
    }

    // Verify the current password server-side. The session this
    // creates is discarded immediately.
    const { error: verifyError } = await anonClient().auth
      .signInWithPassword({ email: auth.user.email, password: current });
    if (verifyError) {
      throw new ApiFailure(
        "current_password_incorrect",
        "The current password is incorrect",
        400,
      );
    }

    const { error: updateError } = await serviceClient().auth.admin
      .updateUserById(auth.user.id, { password: next });
    if (updateError) {
      console.error("change-password: update failed", updateError.message);
      throw new ApiFailure(
        "password_update_failed",
        updateError.message,
        400,
      );
    }

    return success({ password_updated: true, user_id: auth.user.id }, 200);
  });
});
