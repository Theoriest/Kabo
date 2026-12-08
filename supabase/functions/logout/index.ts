// POST /functions/v1/logout — end the caller's session.
//
// Requires the caller's access token: Authorization: Bearer <access_token>
// Revokes the current session's refresh tokens on the auth server.
import { handleOptions } from "../_shared/cors.ts";
import {
  bearerToken,
  failure,
  route,
  success,
  ApiFailure,
} from "../_shared/http.ts";
import { serviceClient } from "../_shared/supabase.ts";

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

    const admin = serviceClient();

    // Validate the token belongs to a real user before touching sessions.
    const { data, error } = await admin.auth.getUser(token);
    if (error || !data.user) {
      throw new ApiFailure("unauthorized", "Invalid or expired token", 401);
    }

    // 'local' revokes only this session's refresh tokens.
    const { error: signOutError } = await admin.auth.admin.signOut(
      token,
      "local",
    );
    if (signOutError) {
      throw new ApiFailure("logout_failed", signOutError.message, 400);
    }

    return success({ signed_out: true, user_id: data.user.id });
  });
});
