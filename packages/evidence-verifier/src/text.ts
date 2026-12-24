// A bundle, a JWKS and their file names are untrusted: a value from them must not be able to imitate this tool's own output on a
// terminal (BCHAT-056). Only printable ASCII passes. That is an allowlist on purpose: control sequences, line breaks, bidirectional
// and invisible characters are too many to list, and every value the backend writes is ASCII.

const MAX_VALUE = 100;
const MAX_LINE = 1000;

const escape = (c: string): string => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0");

/** An untrusted value for a message: a quoted, bounded string, or only the type of anything that is not a scalar. Spaces are escaped too, so padding cannot wrap text to a row of its own. */
export function show(value: unknown): string {
  if (typeof value === "string") {
    const text = value.slice(0, MAX_VALUE).replace(/[^!-~]|['\\]/g, escape);
    return value.length > MAX_VALUE ? `'${text}'... (${value.length} characters)` : `'${text}'`;
  }
  if (typeof value === "object" && value !== null) return Array.isArray(value) ? "(an array)" : "(an object)";
  return String(value);
}

/** One line for the terminal, whatever is in it. Backslashes stay as they are, so Windows paths and values from `show` read normally. */
export function line(text: string): string {
  const safe = text.slice(0, MAX_LINE).replace(/[^ -~]|(?<= ) /g, escape);
  return text.length > MAX_LINE ? `${safe}... (${text.length} characters)` : safe;
}

/** Indented JSON in ASCII: the same value for a parser. JSON.stringify alone leaves DEL, C1, bidirectional and zero-width characters raw. */
export const asciiJson = (value: unknown): string => JSON.stringify(value, null, 2).replace(/[\u007f-\uffff]/g, escape);
