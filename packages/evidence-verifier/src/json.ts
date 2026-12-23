/**
 * The first member name that one object of `text` holds twice, or undefined. JSON.parse keeps the last value in silence, another reader may keep the first,
 * so such a file would say one thing to this verifier and another to whoever reads it. `text` must have passed JSON.parse. Names are compared decoded.
 */
export function duplicateMember(text: string): string | undefined {
  const open: (Set<string> | null)[] = []; // the names seen in each open object; null for an array
  // Outside strings only braces and brackets matter, and a string followed by a colon is a member name.
  for (const [token, name, colon] of text.matchAll(/("[^"\\]*(?:\\.[^"\\]*)*")(\s*:)?|[{}[\]]/g)) {
    if (token === "{") open.push(new Set());
    else if (token === "[") open.push(null);
    else if (token === "}" || token === "]") open.pop();
    else if (colon !== undefined) {
      const key = JSON.parse(name!) as string;
      const seen = open.at(-1);
      if (seen?.has(key)) return key;
      seen?.add(key);
    }
  }
  return undefined;
}
