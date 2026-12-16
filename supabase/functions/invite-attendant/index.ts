// POST /functions/v1/invite-attendant — owner issues a one-time
// attendant invite code.
//
// Requires Authorization: Bearer <owner access token> (deploy WITH
// verify-jwt). Body: { shop_id, email }.
//
// Returns the plaintext code EXACTLY ONCE — only its SHA-256 hash is
// stored (attendant_invites). The attendant redeems it at /signup
// with the same email address; codes are single-use, expire after 7
// days, and cannot be redeemed by a different address.
import { handleOptions } from "../_shared/cors.ts";
import {
  ApiFailure,
  bearerToken,
  failure,
  readJson,
  route,
  success,
} from "../_shared/http.ts";
import { requireString, validateEmail } from "../_shared/validate.ts";
import { sha256Hex } from "../_shared/hash.ts";
import { serviceClient } from "../_shared/supabase.ts";

const INVITE_TTL_HOURS = 168; // 7 days

// 32 unambiguous symbols (no 0/O, 1/I). 32 divides 256, so
// byte % 32 is unbiased. 8 chars ≈ 7.4e11 combinations — safe for a
// single-use, expiry-limited, email-bound code.
const ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";
const CODE_LENGTH = 8;

function randomCode(length: number): string {
  const bytes = crypto.getRandomValues(new Uint8Array(length));
  return Array.from(bytes, (byte) => ALPHABET[byte % ALPHABET.length]).join(
    "",
  );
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
    const { data: auth, error: authError } = await serviceClient().auth
      .getUser(token);
    if (authError || !auth.user) {
      throw new ApiFailure("unauthorized", "Invalid or expired token", 401);
    }

    const body = await readJson(req);
    const shopId = requireString(body, "shop_id", { max: 64 });
    const email = validateEmail(requireString(body, "email", { max: 255 }));

    const admin = serviceClient();

    // Owner-only: membership row must exist and carry the owner role.
    const { data: member } = await admin
      .from("members")
      .select("role")
      .eq("shop_id", shopId)
      .eq("user_id", auth.user.id)
      .maybeSingle();
    if (!member) {
      throw new ApiFailure("forbidden", "not a member of this shop", 403);
    }
    if (member.role !== "owner") {
      throw new ApiFailure(
        "forbidden",
        "only the shop owner can invite attendants",
        403,
      );
    }

    const code = randomCode(CODE_LENGTH);
    const expiresAt = new Date(
      Date.now() + INVITE_TTL_HOURS * 3_600_000,
    ).toISOString();

    const { data: invite, error: insertError } = await admin
      .from("attendant_invites")
      .insert({
        shop_id: shopId,
        invited_by: auth.user.id,
        email,
        code_hash: await sha256Hex(code),
        expires_at: expiresAt,
      })
      .select("expires_at")
      .single();
    if (insertError) {
      console.error("invite-attendant: insert failed", insertError.message);
      throw new ApiFailure(
        "invite_failed",
        "Could not create the invite",
        500,
      );
    }

    return success(
      {
        invite_code: code,
        email,
        shop_id: shopId,
        expires_at: invite.expires_at,
        note: "Shown only now — share it with the attendant. Single use, this email only.",
      },
      201,
    );
  });
});
