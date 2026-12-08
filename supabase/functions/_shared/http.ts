// Shared HTTP helpers: consistent JSON envelope and error handling.
import { corsHeaders } from "./cors.ts";

export type ApiError = {
  ok: false;
  error: { code: string; message: string };
};

export type ApiSuccess<T> = {
  ok: true;
  data: T;
};

function json(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

export function success<T>(data: T, status = 200): Response {
  return json({ ok: true, data } as ApiSuccess<T>, status);
}

export function failure(
  code: string,
  message: string,
  status: number,
): Response {
  return json({ ok: false, error: { code, message } } as ApiError, status);
}

export class ApiFailure extends Error {
  code: string;
  status: number;

  constructor(code: string, message: string, status: number) {
    super(message);
    this.code = code;
    this.status = status;
  }
}

export function badRequest(message: string, code = "bad_request"): never {
  throw new ApiFailure(code, message, 400);
}

// Wraps a handler so any thrown ApiFailure (or unexpected error) becomes a
// clean JSON response instead of an opaque 500.
export async function route(
  req: Request,
  handler: (req: Request) => Promise<Response>,
): Promise<Response> {
  try {
    return await handler(req);
  } catch (err) {
    if (err instanceof ApiFailure) {
      return failure(err.code, err.message, err.status);
    }
    console.error("unhandled error:", err);
    return failure("internal_error", "Unexpected server error", 500);
  }
}

// Reads and parses a JSON body, failing fast on empty/invalid payloads.
export async function readJson(req: Request): Promise<Record<string, unknown>> {
  const text = await req.text();
  if (!text.trim()) badRequest("Request body is required");
  try {
    const body = JSON.parse(text);
    if (typeof body !== "object" || body === null || Array.isArray(body)) {
      badRequest("Request body must be a JSON object");
    }
    return body as Record<string, unknown>;
  } catch {
    return badRequest("Request body is not valid JSON");
  }
}

// Extracts the caller's bearer token from the Authorization header.
export function bearerToken(req: Request): string | null {
  const header = req.headers.get("authorization") ?? "";
  const match = header.match(/^Bearer\s+(.+)$/i);
  return match ? match[1].trim() : null;
}
