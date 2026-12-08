// Shared input validation for the Kabo auth API.
// Mirrors the Supabase Auth policy in supabase/config.jsonc:
// passwords are 8+ characters with letters and digits.
import { badRequest } from "./http.ts";

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
// E.164 international phone numbers, e.g. +254712345678.
const PHONE_RE = /^\+[1-9]\d{6,14}$/;

export type Role = "owner" | "attendant";

export function requireString(
  body: Record<string, unknown>,
  field: string,
  { max = 255, min = 1 }: { max?: number; min?: number } = {},
): string {
  const value = body[field];
  if (typeof value !== "string" || value.trim().length < min) {
    badRequest(`'${field}' is required and must be at least ${min} character(s)`);
  }
  const trimmed = (value as string).trim();
  if (trimmed.length > max) {
    badRequest(`'${field}' must be at most ${max} characters`);
  }
  return trimmed;
}

export function optionalString(
  body: Record<string, unknown>,
  field: string,
  { max = 255 }: { max?: number } = {},
): string | undefined {
  const value = body[field];
  if (value === undefined || value === null || value === "") return undefined;
  if (typeof value !== "string") {
    badRequest(`'${field}' must be a string`);
  }
  const trimmed = value.trim();
  if (trimmed.length > max) {
    badRequest(`'${field}' must be at most ${max} characters`);
  }
  return trimmed;
}

export function validateEmail(email: string): string {
  if (!EMAIL_RE.test(email)) badRequest("'email' must be a valid email address");
  return email.toLowerCase();
}

export function validatePassword(password: string): string {
  if (password.length < 8) {
    badRequest("'password' must be at least 8 characters", "weak_password");
  }
  if (password.length > 72) {
    badRequest("'password' must be at most 72 characters", "weak_password");
  }
  if (!/[A-Za-z]/.test(password) || !/\d/.test(password)) {
    badRequest(
      "'password' must contain both letters and digits",
      "weak_password",
    );
  }
  return password;
}

export function validatePhone(phone: string): string {
  if (!PHONE_RE.test(phone)) {
    badRequest(
      "'phone' must be an E.164 number such as +254712345678",
      "invalid_phone",
    );
  }
  return phone;
}

export function validateRole(role: string | undefined): Role {
  if (role === undefined) return "owner"; // signup flow: the shop owner joins first
  if (role !== "owner" && role !== "attendant") {
    badRequest("'role' must be 'owner' or 'attendant'");
  }
  return role;
}
