// Credential gating for the integration Edge Functions.
// Everything is "ready and waiting": the flows are fully implemented
// but refuse to run until the operator supplies credentials and flips
// the feature flag. See docs/integrations.md for activation steps.

export type Gate = {
  enabled: boolean;
  flag: string;
  missing: string[];
};

export function checkGate(flagEnv: string, requiredEnvs: string[]): Gate {
  const missing = requiredEnvs.filter((name) => !Deno.env.get(name));
  const enabled =
    (Deno.env.get(flagEnv) ?? "").toLowerCase() === "true" && missing.length === 0;
  return { enabled, flag: flagEnv, missing };
}

export function gateBody(gate: Gate, feature: string): Record<string, unknown> {
  return {
    code: `${feature}_disabled`,
    message:
      `${feature} is built and ready, but is not active yet. ` +
      `Set ${gate.flag}=true and provide: ${gate.missing.join(", ") || "the required credentials"}. ` +
      `See docs/integrations.md for the activation checklist.`,
  };
}
