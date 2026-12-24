/** Small shared checks for untrusted JSON from the backend. */
export const isObj = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null;
/**
 * Without the invisible characters that change the direction of text (embeddings, overrides, isolates and marks). An unclosed one also reverses
 * what stands after it in the same paragraph, so a text could make the host, address or amount next to it read as another (BCHAT-074). Letters
 * of right-to-left scripts bring their own direction and need none of them.
 */
export const noBidi = (s: string): string => s.replace(/[\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069]/g, "");
/** The value when it is a string (without direction controls), otherwise the empty string. */
export const str = (v: unknown): string => (typeof v === "string" ? noBidi(v) : "");
/** A non-negative decimal amount as the backend accepts it in a query: digits, optionally a fraction. */
export const DECIMAL_AMOUNT = /^\d{1,15}(?:\.\d{1,18})?$/;
