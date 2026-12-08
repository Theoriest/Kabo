// POST /functions/v1/signup — create a Kabo account.
//
// Body: { email, password, full_name, phone?, role?, shop_name?, kra_pin? }
//   - role defaults to 'owner' (the shop owner signs up first);
//     'attendant' accounts are normally invited by an owner later.
//   - phone is optional and stored for the future phone-OTP 2FA.
//   - shop_name is optional: when given, the shop is created and the new
//     user becomes its owner (shop setup in the same transaction).
//
// Returns the new user, the shop (if requested) and an active session.
import { corsHeaders, handleOptions } from "../_shared/cors.ts";
import {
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
  validateRole,
} from "../_shared/validate.ts";
import { anonClient, serviceClient } from "../_shared/supabase.ts";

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
    const role = validateRole(
      optionalString(body, "role", { max: 20 }),
    );
    const shopName = optionalString(body, "shop_name", { max: 120 });
    const kraPin = optionalString(body, "kra_pin", { max: 20 });

    const admin = serviceClient();
    const { data: created, error: createError } = await admin.auth.admin
      .createUser({
        email,
        password,
        email_confirm: true, // dev stack: email confirmations are off
        ...(phone ? { phone, phone_confirm: true } : {}),
        user_metadata: {
          full_name: fullName,
          ...(phone ? { phone } : {}),
          role,
        },
      });

    if (createError) {
      const msg = createError.message.toLowerCase();
      if (msg.includes("already been registered") || msg.includes("already registered")) {
        return failure("email_taken", "An account with this email already exists", 409);
      }
      if (msg.includes("password")) {
        return failure("weak_password", createError.message, 400);
      }
      return failure("signup_failed", createError.message, 400);
    }

    const user = created.user;

    // Shop setup: when a shop name is given, create the shop and make the
    // new user its owner in the same flow.
    let shop: Record<string, unknown> | null = null;
    if (shopName) {
      const { data: shopData, error: shopError } = await admin.rpc(
        "create_shop",
        {
          p_name: shopName,
          p_owner_user_id: user.id,
          p_kra_pin: kraPin ?? null,
        },
      );
      if (shopError) {
        return failure("shop_setup_failed", shopError.message, 400);
      }
      shop = shopData as Record<string, unknown>;
    }

    // Auto sign-in so the client can go straight to the app.
    const { data: sessionData, error: signInError } = await anonClient().auth
      .signInWithPassword({ email, password });

    if (signInError) {
      // Account exists but auto sign-in failed — client can call /login.
      return success(
        {
          user: { id: user.id, email: user.email, role, full_name: fullName },
          shop,
          session: null,
          message: "Account created; sign in at /functions/v1/login",
        },
        201,
      );
    }

    const session = sessionData.session;
    return success(
      {
        user: {
          id: user.id,
          email: user.email,
          role,
          full_name: fullName,
          phone: phone ?? null,
        },
        shop,
        session: {
          access_token: session.access_token,
          refresh_token: session.refresh_token,
          token_type: session.token_type,
          expires_in: session.expires_in,
          expires_at: session.expires_at,
        },
      },
      201,
    );
  });
});
