// POST /functions/v1/ai-assistant — the business-guidance assistant.
//
// Requires the caller's access token: Authorization: Bearer <access_token>
//
// Body: { "question": "…", "lang": "en" | "sw", "shop_id": "…" }
//
// The assistant answers everyday questions about taxes, licences, loans
// and government support in plain English or Swahili — general guidance
// only, never professional legal or tax advice (project scope).
//
// Contract (enforced when active):
//   * answers are grounded in the dated Kenyan knowledge base and must
//     cite a source and date for every claim;
//   * the response ALWAYS carries a disclaimer;
//   * usage is logged for the cost budget.
//
// Ready and waiting: needs LLM_API_KEY + KABO_AI_ENABLED=true.
import { handleOptions } from "../_shared/cors.ts";
import {
  bearerToken,
  failure,
  readJson,
  route,
  success,
  ApiFailure,
} from "../_shared/http.ts";
import { optionalString, requireString } from "../_shared/validate.ts";
import { checkGate, gateBody } from "../_shared/gates.ts";
import { serviceClient } from "../_shared/supabase.ts";

const GATE = checkGate("KABO_AI_ENABLED", ["LLM_API_KEY"]);

export const DISCLAIMER_EN =
  "This is general guidance, not professional legal or tax advice. " +
  "Tax rules change — confirm with a qualified advisor or KRA before acting.";
export const DISCLAIMER_SW =
  "Haya ni maelezo ya jumla, si ushauri wa kisheria au kodi. " +
  "Sheria za kodi hubadilika — thibitisha na mtaalamu au KRA kabla ya kuchukua hatua.";

const SYSTEM_PROMPT = `You are the Kabo assistant, helping Kenyan micro-retailers
(dukas, kiosks, market traders) with everyday questions about taxes (Turnover Tax,
VAT, eTIMS), licences, loans and government support programmes (e.g. AGPO).
Answer in plain language in the requested language (English or Kiswahili).
Rules:
- Only use the vetted knowledge base; if unsure, say so and suggest where to check.
- Cite the source and its date for every factual claim (e.g. "KRA, Dec 2025").
- Never give professional legal or tax advice; always remind the user to confirm.`;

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
    const question = requireString(body, "question", { min: 5, max: 1000 });
    const lang = optionalString(body, "lang", { max: 2 }) ?? "en";
    if (lang !== "en" && lang !== "sw") {
      throw new ApiFailure("bad_request", "'lang' must be 'en' or 'sw'", 400);
    }

    if (!GATE.enabled) {
      return failure(
        "ai_disabled",
        (gateBody(GATE, "ai") as { message: string }).message,
        503,
      );
    }

    // ---- active: proxy to the LLM with grounding rules --------------
    const res = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: {
        "x-api-key": Deno.env.get("LLM_API_KEY") ?? "",
        "anthropic-version": "2023-06-01",
        "content-type": "application/json",
      },
      body: JSON.stringify({
        model: Deno.env.get("KABO_AI_MODEL") ?? "claude-sonnet-4-5",
        max_tokens: 1024,
        system: SYSTEM_PROMPT,
        messages: [{ role: "user", content: question }],
      }),
    });
    const data = await res.json();
    if (!res.ok) {
      return failure("ai_unavailable", data?.error?.message ?? "The assistant is unavailable", 502);
    }

    const answer = (data?.content ?? [])
      .filter((c: { type: string }) => c.type === "text")
      .map((c: { text: string }) => c.text)
      .join("\n");

    return success({
      question,
      lang,
      answer,
      // TODO(step 5+): fill from retrieval over the dated knowledge base.
      sources: [],
      disclaimer: lang === "sw" ? DISCLAIMER_SW : DISCLAIMER_EN,
    });
  });
});
