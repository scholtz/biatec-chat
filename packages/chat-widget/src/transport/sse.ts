import type { ActionPreviewStatus, ChatEvent, ConsentState } from "@biatec/chat-protocol";

import { isObj, noBidi } from "./guards";

export const CHAT_EVENT_TYPES = [
  "text_delta",
  "tool_status",
  "preview_card",
  "consent_status",
  "sign_in_card",
  "safe_card",
  "data_card",
  "error",
] as const;

const isStr = (v: unknown): v is string => typeof v === "string";
const isInt = (v: unknown): boolean => (typeof v === "number" && Number.isFinite(v)) || (isStr(v) && /^-?\d+$/.test(v));
/** Absent, or an array whose every element passes `ok`. */
const optArray = (v: unknown, ok: (x: unknown) => boolean): boolean => v === undefined || v === null || (Array.isArray(v) && v.every(ok));

const isSafeGroup = (g: unknown): boolean =>
  isObj(g) && isStr(g.name) && isInt(g.threshold) && isInt(g.memberCount) && optArray(g.allowedActions, isStr);
const isSafeProposal = (p: unknown): boolean =>
  isObj(p) &&
  isStr(p.proposalId) &&
  isStr(p.kind) &&
  isStr(p.status) &&
  isInt(p.approvals) &&
  isInt(p.threshold) &&
  isStr(p.proposer) &&
  isStr(p.payloadVersion) &&
  isStr(p.expiryRound);
const isSafe = (s: unknown): boolean =>
  isObj(s) &&
  isStr(s.appId) &&
  isStr(s.address) &&
  isStr(s.name) &&
  isStr(s.network) &&
  optArray(s.yourAddresses, isStr) &&
  optArray(s.signerGroups, isSafeGroup) &&
  optArray(s.pendingProposals, isSafeProposal);
/** Every field SafeCard.vue reads, so a malformed frame is dropped instead of breaking the message list. */
const isSafeCard = (c: unknown): boolean =>
  isObj(c) && isStr(c.source) && isStr(c.network) && Array.isArray(c.safes) && c.safes.every(isSafe) && optArray(c.couldNotRead, isStr);

/** Every field HoldingsCard.vue reads. Amounts must be strings so a number never loses digits above 2^53. */
const isHoldingsAsset = (a: unknown): boolean =>
  isObj(a) && isStr(a.assetId) && isStr(a.unitName) && isStr(a.amount) && isInt(a.decimals) && (a.fiatValue == null || isStr(a.fiatValue));
/** Every field MarketCard.vue reads; every number is a decimal string. */
const isDecimal = (v: unknown): boolean => isStr(v) && /^-?\d+(?:\.\d+)?$/.test(v);
const isMarketCard = (v: Record<string, unknown>): boolean =>
  v.kind === "market" &&
  isStr(v.asOf) &&
  isStr(v.pair) &&
  isDecimal(v.price) &&
  isDecimal(v.change24hPct) &&
  isDecimal(v.high24h) &&
  isDecimal(v.low24h) &&
  isDecimal(v.volume24h) &&
  Array.isArray(v.series) &&
  v.series.every(isDecimal) &&
  (v.source == null || isStr(v.source));
const isDataCard = (v: Record<string, unknown>): boolean =>
  isMarketCard(v) ||
  (v.kind === "holdings" &&
  isStr(v.network) &&
  isStr(v.asOf) &&
  Array.isArray(v.addresses) &&
  v.addresses.every(isStr) &&
  Array.isArray(v.assets) &&
  v.assets.every(isHoldingsAsset) &&
  (v.fiatCurrency == null || isStr(v.fiatCurrency)) &&
  (v.partial == null || typeof v.partial === "boolean"));

/** The statuses of an action preview and its steps (ActionPreviewStatus in the protocol). */
const PREVIEW_STATUSES = ["AwaitingConfirmation", "AwaitingScope", "AwaitingApproval", "Signing", "Submitted", "Completed", "Cancelled", "Expired", "Failed"] as const satisfies readonly ActionPreviewStatus[];
const CONSENT_STATES = ["NotRequired", "Pending", "Approved", "Denied", "TimedOut"] as const satisfies readonly ConsentState[];
// Compile-time exhaustiveness: a status or state added to the protocol must be added here, or the build fails instead of cards being dropped.
const _statusesComplete: [Exclude<ActionPreviewStatus, (typeof PREVIEW_STATUSES)[number]>] extends [never] ? true : never = true;
const _statesComplete: [Exclude<ConsentState, (typeof CONSENT_STATES)[number]>] extends [never] ? true : never = true;
void _statusesComplete;
void _statesComplete;
/** An RFC 3339 timestamp the browser can parse. */
const isTime = (v: unknown): boolean => isStr(v) && !Number.isNaN(Date.parse(v));
/** Absent, null or a string. */
const optStr = (v: unknown): boolean => v === undefined || v === null || isStr(v);

const isAssetAmount = (a: unknown): boolean =>
  isObj(a) && isStr(a.assetId) && isStr(a.symbol) && isStr(a.amount) && isInt(a.decimals) && optStr(a.fiatValue) && optStr(a.fiatCurrency);
const isActionStep = (s: unknown): boolean =>
  isObj(s) &&
  isStr(s.stepId) &&
  isInt(s.index) &&
  isStr(s.title) &&
  isStr(s.status) &&
  (PREVIEW_STATUSES as readonly string[]).includes(s.status) &&
  isStr(s.groupHash) &&
  optStr(s.from) &&
  optStr(s.to) &&
  optArray(s.assets, isAssetAmount) &&
  optStr(s.feeAmount) &&
  optStr(s.slippagePercent) &&
  optStr(s.simulationSummary) &&
  optStr(s.transactionId) &&
  optStr(s.explorerUrl);
/** Every field ActionPreviewCard.vue reads. A malformed frame is dropped rather than breaking the message list (BCHAT-025). */
export const isActionPreview = (p: unknown): boolean =>
  isObj(p) &&
  isStr(p.previewId) &&
  isStr(p.capability) &&
  isStr(p.intent) &&
  isStr(p.network) &&
  isStr(p.genesisId) &&
  isStr(p.status) &&
  (PREVIEW_STATUSES as readonly string[]).includes(p.status) &&
  isTime(p.expiresAt) &&
  Array.isArray(p.steps) &&
  p.steps.every(isActionStep) &&
  (p.limit == null || (isObj(p.limit) && isStr(p.limit.bucket) && isStr(p.limit.remaining) && isStr(p.limit.currency))) &&
  (p.expectsAuthenticatorApproval == null || typeof p.expectsAuthenticatorApproval === "boolean") &&
  optStr(p.approvalReason);
export const isConsentStatus = (c: unknown): boolean =>
  isObj(c) && isStr(c.previewId) && isStr(c.stepId) && isStr(c.state) && (CONSENT_STATES as readonly string[]).includes(c.state) && optStr(c.bindingCode) && (c.expiresAt == null || isTime(c.expiresAt));

/** Narrow an unknown JSON value to a ChatEvent: the discriminator and the required fields of that event type. */
export function isChatEvent(v: unknown): v is ChatEvent {
  if (!isObj(v) || !isStr(v.type)) return false;
  switch (v.type) {
    case "text_delta":
      return isStr(v.text);
    case "tool_status":
      return isStr(v.toolCallId) && isStr(v.label) && isStr(v.state);
    case "preview_card":
      return isActionPreview(v.preview);
    case "consent_status":
      return isConsentStatus(v.consent);
    case "sign_in_card":
      return isStr(v.signInUrl) && isStr(v.reason) && typeof v.unavailable === "boolean";
    case "safe_card":
      return isSafeCard(v.card);
    case "data_card":
      return isDataCard(v);
    case "error":
      return isStr(v.code) && isStr(v.message) && typeof v.retryable === "boolean";
    default:
      return false;
  }
}

/** Largest whole stream (characters) and number of events one reply may take. */
export const MAX_STREAM_CHARS = 16_000_000;
export const MAX_STREAM_EVENTS = 5_000;

/** Largest SSE frame (one event's data) or unterminated line the widget buffers. A real event is a few KiB (BCHAT-025). */
export const MAX_FRAME_CHARS = 1_000_000;

/** One completed server-sent event: the `event:` name (empty when the frame had none) and its joined `data:` lines. */
export interface SseFrame {
  event: string;
  data: string;
}

/** Incremental server-sent-events parser. Feed text chunks; it returns the events completed so far. */
export class SseParser {
  private buffer = "";
  private data: string[] = [];
  private event = "";
  private dataChars = 0;
  /** Set when a frame or line exceeded {@link MAX_FRAME_CHARS}; the parser then buffers nothing more. */
  overflowed = false;

  /** The data payloads completed so far (the event name is ignored: the chat stream's JSON carries its own `type`). */
  push(chunk: string): string[] {
    return this.pushFrames(chunk).map((f) => f.data);
  }

  /** The events completed so far, with their `event:` name (the consent stream names its events that way). */
  pushFrames(chunk: string): SseFrame[] {
    if (this.overflowed) return [];
    this.buffer += chunk;
    const out: SseFrame[] = [];
    for (;;) {
      const m = /\r\n|\n|\r/.exec(this.buffer);
      if (!m) break;
      // A lone trailing CR may be the first half of CRLF: wait for more input.
      if (m[0] === "\r" && m.index + 1 === this.buffer.length) break;
      const line = this.buffer.slice(0, m.index);
      this.buffer = this.buffer.slice(m.index + m[0].length);
      if (line === "") {
        if (this.data.length) out.push({ event: this.event, data: this.data.join("\n") });
        this.data = [];
        this.event = "";
        this.dataChars = 0;
      } else if (line.startsWith("data:")) {
        this.dataChars += line.length;
        if (this.dataChars > MAX_FRAME_CHARS) return this.overflow(out);
        this.data.push(line.slice(5).replace(/^ /, ""));
      } else if (line.startsWith("event:")) {
        this.event = line.slice(6).replace(/^ /, "").slice(0, 64);
      }
      // id:, retry: and comment lines carry nothing we need.
    }
    // No line break yet and already too long: nothing legitimate looks like this.
    if (this.buffer.length > MAX_FRAME_CHARS) return this.overflow(out);
    return out;
  }

  /** Events completed before the oversized frame are still returned; nothing after it is read. */
  private overflow(out: SseFrame[]): SseFrame[] {
    this.overflowed = true;
    this.buffer = "";
    this.data = [];
    this.event = "";
    return out;
  }
}

/** Marks the end of a stream that went over the bounds (a frame, the whole stream, or the number of events). */
const STREAM_TOO_BIG = Symbol("stream too big");

/**
 * The one reader both streams share: frames in order, bounded as a whole (not just per frame: endless comment lines, or
 * endless small events, end the stream), and the reader is released however it ends. An over-bound stream yields the
 * marker after the frames completed before the bound was hit, and its body is cancelled.
 */
async function* readFrames(body: ReadableStream<Uint8Array>): AsyncGenerator<SseFrame | typeof STREAM_TOO_BIG> {
  const reader = body.getReader();
  const decoder = new TextDecoder();
  const parser = new SseParser();
  let total = 0;
  let events = 0;
  try {
    for (;;) {
      const { value, done } = await reader.read();
      const chunk = done ? "" : decoder.decode(value, { stream: true });
      total += chunk.length;
      const frames = done ? [] : parser.pushFrames(chunk);
      events += frames.length;
      const tooBig = parser.overflowed || total > MAX_STREAM_CHARS || events > MAX_STREAM_EVENTS;
      yield* frames;
      if (tooBig) {
        // Cancelled before the marker is handed over: the consumer returns at the marker, so nothing after it would run.
        await reader.cancel().catch(() => undefined);
        yield STREAM_TOO_BIG;
        return;
      }
      if (done) return;
    }
  } finally {
    reader.releaseLock();
  }
}

/** Read a fetch response body as typed chat events. Malformed or unknown payloads are skipped, and an incomplete final frame is discarded (SSE spec). */
export async function* readChatEvents(body: ReadableStream<Uint8Array>): AsyncGenerator<ChatEvent> {
  for await (const frame of readFrames(body)) {
    if (frame === STREAM_TOO_BIG) {
      // End the stream with an error the UI shows in the user's language.
      yield { type: "error", code: "stream_too_large", message: "", retryable: false } as ChatEvent;
      return;
    }
    let parsed: unknown;
    try {
      // Every text of an event is untrusted (a reply, an intent, the name of an asset or a safe) and ends up beside addresses and amounts.
      parsed = JSON.parse(frame.data, (_key, v: unknown) => (typeof v === "string" ? noBidi(v) : v));
    } catch {
      continue;
    }
    if (isChatEvent(parsed)) yield parsed;
  }
}

/**
 * Read a fetch response body as named events (the consent stream: `consent_status`, `confirm_result`, `error`).
 * An over-bound stream simply ends; the consent follower then falls back to polling.
 */
export async function* readNamedEvents(body: ReadableStream<Uint8Array>): AsyncGenerator<SseFrame> {
  for await (const frame of readFrames(body)) {
    if (frame === STREAM_TOO_BIG) return;
    yield frame;
  }
}
