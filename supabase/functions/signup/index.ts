// POST /functions/v1/signup — create a Kabo account.
//
// ANTI-ENUMERATION CONTRACT: the response is deliberately uniform. It
// never reveals whether the email/phone already had an account — a
// duplicate signup returns exactly the same 201 envelope as a fresh
// one, and creates nothing. The client chains straight into /login
// with the same credentials (see docs/auth-api.md).
//
// Body: { email, password, full_name, phone?, shop_name?, kra_pin?, invite_code? }
//   - email / password / full_name are the only strictly required
//     fields (the active login identity + the display name used on
//     receipts and in the audit trail).
//   - phone is optional, kept for the phone-OTP login / 2FA flows.
//   - shop_name (+ optional kra_pin) creates the shop and the owner
//     membership in the same flow. If shop setup faults, the response
//     stays uniform and the client recovers through the post-login
//     "create your shop" step — a distinct error here would leak that
//     the email was new.
//   - invite_code: ATTENDANT signup only. Codes are issued by owners
//     via /invite-attendant, are single-use, expire, and are bound to
//     this exact email. Attendants cannot self-register without one.
//   - "role" is no longer part of the contract: owner is implicit,
//     attendant only via invite_code. A legacy role:"attendant" with
//     no code is rejected with 403 invite_required.
//
// Returns 201 { message, next_step: "login" } — always, for new and
// existing accounts alike. GoTrue's public signup endpoint is
// disabled (enable_signup=false in supabase/config.jsonc), so this
// function is the only path that creates users.
import { handleOptions } from "../_shared/cors.ts";
import {
  ApiFailure,
  badRequest,
  failure,
  readJson,
  route,
  success,
} from "../_shared/http.ts";
import {
  optionalString,
  requireString,
  validateEmail,
  validatePassword,
  validatePhone,
} from "../_shared/validate.ts";
import { sha256Hex } from "../_shared/hash.ts";
import { serviceClient } from "../_shared/supabase.ts";
import type { SupabaseClient } from "npm:@supabase/supabase-js@2";

// The one and only success body. Identical for new and existing
// accounts — do not add account-specific fields here.
const SIGNUP_OK = {
  message:
    "Signup received. If this account is new it is ready — sign in to continue.",
  next_step: "login",
};

// GoTrue surfaces duplicate email/phone as "…already registered…".
// Anything else is a genuine failure and must NOT be masked as
// success (a silent failure would strand a real new user).
function isDuplicateError(message: string): boolean {
  return /already.{0,60}regist/i.test(message);
}

// Best-effort release of a claimed invite when the account could not
// be created — the owner's code stays usable.
async function releaseInvite(admin: SupabaseClient, inviteId: string) {
  const { error } = await admin
    .from("attendant_invites")
    .update({ used_at: null })
    .eq("id", inviteId)
    .not("used_at", "is", null);
  if (error) {
    console.error("signup: could not release invite", inviteId, error.message);
  }
}

Deno.serve((req) => {
  if (req.method === "OPTIONS") return handleOptions();

  return route(req, async () => {
    if (req.method !== "POST") {
      return failure("method_not_allowed", "Use POST", 405);
    }

    const body = await readJson(req);
    const email = validateEmail(requireString(body, "email", { max: 255 }));
    const password = validatePassword(
      requireString(body, "password", { max: 72, min: 8 }),
    );
    const fullName = requireString(body, "full_name", { max: 120 });
    const phoneRaw = optionalString(body, "phone", { max: 20 });
    const phone = phoneRaw ? validatePhone(phoneRaw) : undefined;
    const shopName = optionalString(body, "shop_name", { max: 120 });
    const kraPin = optionalString(body, "kra_pin", { max: 20 });
    const inviteCode = optionalString(body, "invite_code", { max: 64 });
    const legacyRole = optionalString(body, "role", { max: 20 });

    // ---- Contract checks (all pre-existence: safe to reject loudly) ----
    if (
      legacyRole !== undefined &&
      legacyRole !== "owner" &&
      legacyRole !== "attendant"
    ) {
      badRequest("'role' must be 'owner' or 'attendant'");
    }
    if (legacyRole === "attendant" && !inviteCode) {
      throw new ApiFailure(
        "invite_required",
        "Attendant accounts are created by a shop owner — an invite code is required",
        403,
      );
    }
    if (legacyRole === "owner" && inviteCode) {
      badRequest("'role' cannot be 'owner' when an invite_code is supplied");
    }
    if (inviteCode && (shopName || kraPin)) {
      badRequest(
        "attendant signups do not create a shop — drop 'shop_name'/'kra_pin'",
      );
    }
    if (kraPin && !shopName) {
      badRequest("'kra_pin' requires 'shop_name'");
    }

    const admin = serviceClient();
    const attendant = inviteCode !== undefined;

    // ---- Attendant path: claim the invite FIRST --------------------
    // The claim (consume_attendant_invite) is a single atomic UPDATE:
    // single-use, expiry-checked, email-bound. Claiming before user
    // creation means two racing redemptions can never both win; if
    // account creation then fails, the claim is released below.
    let invite: { id: string; shop_id: string; invited_by: string } | null =
      null;
    if (inviteCode) {
      const { data: claimed, error: claimError } = await admin.rpc(
        "consume_attendant_invite",
        { p_code_hash: await sha256Hex(inviteCode), p_email: email },
      );
      const row = (!claimError && Array.isArray(claimed))
        ? (claimed[0] as
          | { id: string; shop_id: string; invited_by: string }
          | undefined)
        : undefined;
      if (!row) {
        console.warn(
          "signup: invite rejected",
          claimError ? claimError.message : "no matching invite",
        );
        throw new ApiFailure(
          "invite_invalid",
          "This invite code is invalid, expired, already used, or does not match this email",
          403,
        );
      }
      invite = row;
    }

    // ---- Create the auth user (admin API) --------------------------
    const { data: created, error: createError } = await admin.auth.admin
      .createUser({
        email,
        password,
        email_confirm: true, // dev stack: email confirmations are off
        ...(phone ? { phone, phone_confirm: true } : {}),
        user_metadata: {
          full_name: fullName,
          ...(phone ? { phone } : {}),
          // Always explicit: the profiles trigger defaults a missing
          // role to 'attendant', which would break owner accounts.
          role: attendant ? "attendant" : "owner",
        },
      });

    if (createError) {
      // Duplicate email/phone: answer EXACTLY like a fresh signup so
      // the caller cannot tell the difference. Nothing was created and
      // the existing account (and its password) is untouched.
      if (isDuplicateError(createError.message)) {
        if (invite) await releaseInvite(admin, invite.id);
        return success(SIGNUP_OK, 201);
      }
      if (invite) await releaseInvite(admin, invite.id);
      if (createError.message.toLowerCase().includes("password")) {
        return failure("weak_password", createError.message, 400);
      }
      console.error("signup: createUser failed", createError.message);
      return failure("signup_failed", createError.message, 400);
    }

    const user = created.user;

    // ---- Attendant: attach to the owner's shop ---------------------
    if (invite) {
      const { error: memberError } = await admin.from("members").insert({
        shop_id: invite.shop_id,
        user_id: user.id,
        role: "attendant",
        invited_by: invite.invited_by,
      });
      if (memberError) {
        // Roll the whole redemption back: the code must not be burned
        // by a failed signup.
        const { error: deleteError } = await admin.auth.admin.deleteUser(
          user.id,
        );
        await releaseInvite(admin, invite.id);
        console.error(
          "signup: member insert failed",
          memberError.message,
          deleteError ? `user delete: ${deleteError.message}` : "",
        );
        throw new ApiFailure(
          "signup_failed",
          "Could not attach the attendant to the shop — nothing was changed, try again",
          500,
        );
      }
    }

    // ---- Owner: shop setup (optional bundle) -----------------------
    // A failure here must NOT change the response: it happens only on
    // the new-account path, so a distinct error would reveal that the
    // email was new. Log it; the client recovers via the post-login
    // "create your shop" step (create_shop RPC).
    if (!attendant && shopName) {
      const { error: shopError } = await admin.rpc("create_shop", {
        p_name: shopName,
        p_owner_user_id: user.id,
        p_kra_pin: kraPin ?? null,
      });
      if (shopError) {
        console.error("signup: shop setup failed", shopError.message);
      }
    }

    // Uniform success — no user, no shop, no session, ever.
    return success(SIGNUP_OK, 201);
  });
});
