// Hashing helpers shared by the signup and invite-attendant functions.

// SHA-256 of a string as lowercase hex — used for invite codes so the
// plaintext never touches the database.
export async function sha256Hex(text: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(text),
  );
  return Array.from(new Uint8Array(digest))
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}
