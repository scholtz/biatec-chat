import { afterEach, beforeEach, describe, expect, it, vi, type Mock } from "vitest";
import { defineComponent, h } from "vue";
import { mount, type VueWrapper } from "@vue/test-utils";
import type { ActionPreview, ActionPreviewStatus, ChatEvent, ConsentStatus } from "@biatec/chat-protocol";
import { useActivity } from "../src/components/activity/model";
import { isPartial } from "../src/components/cards/model";
import ActionPreviewCard from "../src/components/cards/ActionPreviewCard.vue";
import { ConsentClient, type ConsentApi, type ConsentPoll, type ConsentStreamEvent } from "../src/components/chat/consent";
import { previewValueEur, toConfirmResult, type ConfirmResult } from "../src/components/chat/previews";
import { useChat, type ChatServices } from "../src/components/chat/useChat";
import { SseParser, TransportError } from "../src/transport";

// ---- fixtures -------------------------------------------------------------------------------------------------------

const CODE = "482913";
const T0 = Date.parse("2030-01-01T12:00:00Z");
const iso = (ms: number) => new Date(ms).toISOString();

function preview(status: ActionPreviewStatus = "AwaitingConfirmation", over: Partial<ActionPreview> = {}): ActionPreview {
  return {
    previewId: "p1",
    capability: "swap",
    intent: "Swap 100 USDC for ALGO",
    network: "algorand-testnet",
    genesisId: "testnet-v1.0",
    status,
    expectsAuthenticatorApproval: true,
    expiresAt: iso(Date.now() + 1_800_000),
    steps: [{ stepId: "s1", index: 0, title: "Swap", status, groupHash: "HASH-1", assets: [{ assetId: "1", symbol: "USDC", amount: "100", decimals: 6 }] }],
    ...over,
  };
}
const pending = (over: Partial<ConsentStatus> = {}): ConsentStatus => ({ previewId: "p1", stepId: "s1", state: "Pending", bindingCode: CODE, expiresAt: iso(Date.now() + 300_000), ...over });
const ended = (state: ConsentStatus["state"]): ConsentStatus => ({ previewId: "p1", stepId: "s1", state, bindingCode: CODE });
const result = (status: string, over: Partial<ConfirmResult> = {}): ConfirmResult => ({ status, message: "", txIds: [], consent: null, reauthorizeScope: null, raw: { status }, ...over });
const status = (consent: ConsentStatus): ConsentStreamEvent => ({ kind: "status", consent });
const done = (r: ConfirmResult): ConsentStreamEvent => ({ kind: "result", result: r });

/** Resolves when the signal aborts: a stream that stays open. */
const open = (signal?: AbortSignal) => new Promise<void>((r) => signal?.addEventListener("abort", () => r(), { once: true }));

/** A ConsentApi whose three calls are mocks typed with the calls' own signatures (so it is assignable to ConsentApi). */
interface Fake extends ConsentApi {
  poll: Mock<ConsentApi["poll"]>;
  stream: Mock<ConsentApi["stream"]>;
  prediction: Mock<ConsentApi["prediction"]>;
}
function fakeConsent(over: Partial<ConsentApi> = {}): Fake {
  return {
    poll: vi.fn<ConsentApi["poll"]>(async () => ({ ok: true, consent: pending(), result: null })),
    stream: vi.fn<ConsentApi["stream"]>(async function* (_id: string, signal?: AbortSignal) {
      yield status(pending());
      await open(signal);
    }),
    prediction: vi.fn<ConsentApi["prediction"]>(async () => null),
    ...over,
  } as Fake;
}

/** The widget's chat composable, mounted the way the widget does, with the preview card delivered through a reply. */
async function mountChat(consent: ConsentApi | undefined, events: ChatEvent[], extra: Partial<ChatServices> = {}) {
  const confirm = vi.fn(async () => result("consent_pending", { consent: pending() }));
  const cancelPreview = vi.fn(async () => true);
  const onEvent = vi.fn();
  const onConfirmed = vi.fn();
  const svc: ChatServices = {
    transport: {
      open: vi.fn(async () => "success" as const),
      retryOnSignIn: vi.fn(async () => true),
      send: vi.fn(async function* () {
        for (const e of events) yield e;
      }),
      dispose: vi.fn(),
    },
    auth: { session: vi.fn(async () => null), startLogin: vi.fn(), startElevate: vi.fn(), status: vi.fn(), logoutUrl: vi.fn(() => "") } as unknown as ChatServices["auth"],
    previews: { confirm },
    cancelPreview,
    consent,
    onEvent,
    onConfirmed,
    ...extra,
  };
  let chat!: ReturnType<typeof useChat>;
  const wrapper: VueWrapper = mount(defineComponent({ setup: () => ((chat = useChat(svc)), () => h("div")) }));
  await chat.send("swap");
  await settle();
  return { svc, chat, wrapper, confirm, cancelPreview, onEvent, onConfirmed, entry: () => chat.messages[1]!.previews![0]! };
}

/** Let promise continuations (and timers due now) run. */
const settle = () => vi.advanceTimersByTimeAsync(0);
const advance = (ms: number) => vi.advanceTimersByTimeAsync(ms);

let wrapper: VueWrapper | null = null;
beforeEach(() => {
  vi.useFakeTimers({ now: T0, toFake: ["setTimeout", "clearTimeout", "setInterval", "clearInterval", "Date"] });
  vi.spyOn(Math, "random").mockReturnValue(0); // no jitter: backoff steps land exactly
});
afterEach(() => {
  wrapper?.unmount();
  wrapper = null;
  vi.useRealTimers();
  vi.restoreAllMocks();
  Object.defineProperty(document, "visibilityState", { value: "visible", configurable: true });
});

// ---- following a consent ---------------------------------------------------------------------------------------------

describe("following a phone approval", () => {
  it("opens the consent stream once after consent_pending, keeps the code while pending, and shows the submitted result", async () => {
    let release!: () => void;
    const gate = new Promise<void>((r) => (release = r));
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(pending());
        await gate;
        yield status(ended("Approved"));
        yield done(result("submitted", { txIds: ["TX1"] }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();

    expect(consent.stream).toHaveBeenCalledTimes(1);
    expect(consent.poll).not.toHaveBeenCalled();
    expect(m.entry().preview.status).toBe("AwaitingApproval");
    expect(m.entry().consent).toMatchObject({ state: "Pending", bindingCode: CODE });

    release();
    await settle();
    expect(m.entry().preview.status).toBe("Submitted");
    expect(m.entry().preview.steps[0]!.transactionId).toBe("TX1");
    expect(m.entry().consent).toBeNull(); // the step has settled: the consent, and its code, are gone
    expect(consent.stream).toHaveBeenCalledTimes(1);
    // Activity hears about the consent and the settled preview.
    expect(m.onEvent).toHaveBeenCalledWith(expect.objectContaining({ type: "consent_status" }));
    expect(m.onEvent).toHaveBeenCalledWith(expect.objectContaining({ type: "preview_card", preview: expect.objectContaining({ status: "Submitted" }) }));
  });

  it("a landed result settles the step the consent was for", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(pending());
        yield status(ended("Approved"));
        yield done(result("landed", { txIds: ["TXL"] }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe("Completed");
  });

  it.each([
    ["denied on the phone", ended("Denied"), result("failed", { message: "server text" }), "Cancelled", "rejected on your phone".toLowerCase(), "You rejected this on your phone"],
    ["timed out", ended("TimedOut"), result("failed", { message: "server text" }), "Expired", "timed out", "The approval timed out"],
    ["wrong code three times", ended("Denied"), result("failed", { errorCode: "code_failed" }), "Cancelled", "rejected", "binding code was entered wrongly"],
  ])("%s: its own text, the card stops waiting, the code is gone", async (_name, state, outcome, previewStatus, _badge, noteStart) => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(pending());
        yield status(state);
        yield done(outcome);
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe(previewStatus);
    expect(m.entry().note).toContain(noteStart);
    expect(m.entry().consent!.bindingCode).toBeNull();
    expect(m.entry().consent!.state).toBe(state.state);
  });

  it("a final status with no outcome still ends the card", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Denied"));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe("Cancelled");
    expect(consent.poll).not.toHaveBeenCalled();
  });

  it("an approved consent whose resume failed shows the reason and leaves the waiting state", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Approved"));
        yield done(result("failed", { errorCode: "resume_failed", message: "x" }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe("Failed");
    expect(m.entry().note).toContain("could not be used");
  });

  it("no_active_device on the confirm answer says a phone must be set up", async () => {
    const consent = fakeConsent();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("failed", { errorCode: "no_active_device", message: "Enroll the Biatec authenticator" }));
    await m.chat.confirmPreview("p1");
    expect(m.entry().note).toContain("no phone is set up");
    expect(consent.stream).not.toHaveBeenCalled();
  });

  it.each([
    ["client_paused", "paused this site"],
    ["soft_cap", "hourly spending limit"],
    ["soft_cap_unknown_value", "could not be determined"],
    ["unproven_client_blocked", "could not prove its domain"],
    ["consent_unsupported", "cannot be approved on your phone"],
    ["too_many_pending", "try again in a little while"],
    ["evidence_unavailable", "the record of this action cannot be written"],
  ])("%s on the confirm answer shows its own text", async (errorCode, text) => {
    const m = await mountChat(fakeConsent(), [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("failed", { errorCode, message: "The backend says so" }));
    await m.chat.confirmPreview("p1");
    expect(m.entry().note).toContain(text);
    expect(m.entry().preview.status).toBe("AwaitingConfirmation"); // still confirmable
  });

  it("an unknown reason falls back to the backend's message", async () => {
    const m = await mountChat(fakeConsent(), [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("failed", { errorCode: "something_new", message: "The backend says so" }));
    await m.chat.confirmPreview("p1");
    expect(m.entry().note).toBe("The backend says so");
  });

  it("a second round of consent (the first approval could not be used) is followed, three more rounds at most", async () => {
    let round = 0;
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        round++;
        yield status(pending());
        yield status(ended("Approved"));
        yield done(result("consent_pending", { consent: pending({ bindingCode: "111111" }) }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await advance(1_000);
    expect(round).toBe(4); // the first, then three more rounds
    expect(consent.stream).toHaveBeenCalledTimes(4);
    // A fourth new round is not followed: the card stops waiting and says it cannot be followed any more.
    expect(m.entry().unknown).toBe("HASH-1");
    expect(m.entry().note).toContain("can no longer be followed");
  });

  it("closes the connection of a stream attempt when it ends, however it ends", async () => {
    let signalSeen: AbortSignal | undefined;
    const consent = fakeConsent({
      stream: vi.fn(async function* (_id: string, signal?: AbortSignal) {
        signalSeen = signal;
        yield status(ended("Approved"));
        yield done(result("submitted", { txIds: ["TX"] }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe("Submitted");
    expect(signalSeen?.aborted).toBe(true);
  });

  it("the backend's phone-approval prediction is loaded once when the card is shown; a failure shows nothing", async () => {
    const ok = fakeConsent({ prediction: vi.fn(async () => "Above your threshold: approval on your phone is needed") });
    const a = await mountChat(ok, [{ type: "preview_card", preview: preview() }]);
    expect(ok.prediction).toHaveBeenCalledTimes(1);
    // A card re-sent while still awaiting confirmation is not asked about again.
    await a.chat.send("again");
    expect(ok.prediction).toHaveBeenCalledTimes(1);
    expect(a.entry().prediction).toBe("Above your threshold: approval on your phone is needed");
    a.wrapper.unmount();

    const bad = fakeConsent({ prediction: vi.fn(async () => Promise.reject(new Error("down"))) });
    const b = await mountChat(bad, [{ type: "preview_card", preview: preview() }]);
    wrapper = b.wrapper;
    expect(b.entry().prediction ?? null).toBeNull();
  });

  it("an approval whose outcome has not arrived yet keeps being followed, and the poll brings the outcome", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Approved")); // the stream drops before confirm_result
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: ended("Approved"), result: result("submitted", { txIds: ["TXA"] }) })),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await advance(2_000);
    expect(consent.poll).toHaveBeenCalledTimes(1);
    expect(m.entry().preview.status).toBe("Submitted");
  });

  it("something unexpected thrown while applying an answer does not leave the card waiting", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Approved"));
        yield done(result("submitted", { txIds: ["TX"] }));
      }),
    });
    let calls = 0;
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }], {
      onEvent: vi.fn(() => {
        if (++calls > 1) throw new Error("subscriber broke"); // the first call is the earlier preview card
      }),
    });
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).not.toBe("AwaitingApproval");
  });

  it.each([
    ["sign_in_required", "Your session ended"],
    ["agent_paused", "The agent was paused"],
    ["agent_analyze_only", "analyze only"],
  ])("%s at the end of an approval closes the card: the backend cancelled the step, so a Confirm would be refused", async (outcome, text) => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Approved"));
        yield done(result(outcome));
      }),
    });
    const onCancelled = vi.fn();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }], { onCancelled });
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe("Cancelled");
    expect(m.entry().note).toContain(text);
    expect(m.entry().note).toContain("Nothing was signed");
    expect(m.entry().needsSignIn).toBe(outcome === "sign_in_required");
    expect(onCancelled).not.toHaveBeenCalled(); // not the user's own cancel
  });

  it("an outage after the approval leaves the card confirmable: the backend put the preview back", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Approved"));
        yield done(result("sign_in_unavailable"));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe("AwaitingConfirmation");
    expect(m.entry().consent).toBeNull();
  });

  it.each([
    ["action_cancelled", "Denied", "Cancelled", "was cancelled before it was signed"],
    ["action_failed", "Approved", "Failed", "its transaction did not go through"],
    ["evidence_unavailable", "Approved", "Failed", "the record of this action cannot be written"],
  ] as const)("%s at the end of an approval closes the card and has its own text", async (errorCode, state, card, text) => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended(state));
        yield done(result("failed", { errorCode, message: "The backend says so" }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe(card);
    expect(m.entry().note).toContain(text);
    if (state === "Denied") expect(m.entry().consent).toBeNull(); // not shown as rejected on the phone
  });

  describe("Activity: rejected on the phone, or cancelled somewhere else", () => {
    async function logged(errorCode: string | null, path: "stream" | "poll") {
      const end = errorCode === null ? null : result("failed", { errorCode });
      const consent = fakeConsent({
        stream: vi.fn(async function* () {
          if (path === "poll") return;
          yield status(ended("Denied"));
          if (end) yield done(end);
        }),
        poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: ended("Denied"), result: end })),
      });
      const activity = useActivity();
      const m = await mountChat(consent, [], { onEvent: (e) => activity.record(e), onCancelled: (id) => activity.markCancelled(id) });
      wrapper = m.wrapper;
      m.chat.messages.length = 0;
      activity.record({ type: "preview_card", preview: preview() });
      m.svc.transport.send = async function* () {
        yield { type: "preview_card", preview: preview() } as ChatEvent;
      };
      await m.chat.send("swap");
      await m.chat.confirmPreview("p1");
      await advance(2_000);
      expect(m.entry().preview.status).toBe("Cancelled");
      return activity.entries.map((e) => e.title);
    }
    it.each(["stream", "poll"] as const)("a cancel in another tab is not logged as rejected on the phone (%s)", async (path) => {
      const titles = await logged("action_cancelled", path);
      expect(titles).not.toContain("consentDenied");
      expect(titles).toContain("previewCancelled");
    });
    it.each([
      ["consent_denied", "stream"],
      ["consent_denied", "poll"],
      [null, "stream"],
      [null, "poll"],
    ] as const)("a real denial (%s, %s) is logged once", async (code, path) => {
      expect((await logged(code, path)).filter((t) => t === "consentDenied")).toHaveLength(1);
    });
  });

  it("a NotRequired consent state does not close the card: it keeps being followed", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("NotRequired"));
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: ended("Approved"), result: result("submitted", { txIds: ["TXN"] }) })),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await advance(2_000);
    expect(m.entry().preview.status).toBe("Submitted");
  });

  it("a denial after an earlier step already landed does not say nothing was signed", async () => {
    const twoSteps = preview("AwaitingConfirmation", {
      steps: [
        { stepId: "s1", index: 0, title: "One", status: "Completed", groupHash: "H1", transactionId: "TX1" },
        { stepId: "s2", index: 1, title: "Two", status: "AwaitingConfirmation", groupHash: "H2" },
      ],
    });
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status({ ...ended("Denied"), stepId: "s2" });
        yield done(result("failed"));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: twoSteps }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ stepId: "s2" }) }));
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().note).toContain("Steps that already completed stay completed");
    // Activity is not told this was a receipt.
    expect(m.onEvent).not.toHaveBeenCalledWith(expect.objectContaining({ type: "preview_card", preview: expect.objectContaining({ status: "Completed" }) }));
    expect(m.entry().note).not.toContain("Nothing was signed");
    expect(m.entry().preview.steps[0]!.status).toBe("Completed");
    expect(m.entry().preview.status).toBe("Cancelled");
  });

  it("an earlier step that lands after a later one ended does not make the whole action completed", async () => {
    const p = preview("AwaitingConfirmation", {
      steps: [
        { stepId: "s1", index: 0, title: "One", status: "Submitted", groupHash: "H1", transactionId: "TX1" },
        { stepId: "s2", index: 1, title: "Two", status: "AwaitingConfirmation", groupHash: "H2" },
      ],
    });
    let landed = false;
    const activity = useActivity();
    const m = await mountChat(undefined, [{ type: "preview_card", preview: p }], {
      previews: { confirm: vi.fn(), reconcile: vi.fn(async () => (landed ? result("landed", { txIds: ["TX1"] }) : result("submitted"))) },
      onEvent: (e) => activity.record(e),
    });
    wrapper = m.wrapper;
    await m.chat.cancelPreview("p1");
    expect(m.entry().preview.status).toBe("Submitted");
    landed = true;
    m.chat.checkPreview("p1");
    await settle();
    expect(m.entry().preview.steps.map((s) => s.status)).toEqual(["Completed", "Cancelled"]);
    expect(isPartial(m.entry().preview)).toBe(true);
    expect(activity.entries.map((e) => e.title)).toEqual(["partial"]); // not "Completed · receipt"
  });

  it("an older prediction answer that arrives late does not overwrite the refreshed one", async () => {
    const answers: Array<(v: string) => void> = [];
    const consent = fakeConsent({ prediction: vi.fn(() => new Promise<string | null>((r) => answers.push(r))) });
    const twoSteps = preview("AwaitingConfirmation", {
      steps: [
        { stepId: "s1", index: 0, title: "One", status: "AwaitingConfirmation", groupHash: "H1" },
        { stepId: "s2", index: 1, title: "Two", status: "AwaitingConfirmation", groupHash: "H2" },
      ],
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: twoSteps }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("landed", { txIds: ["T1"] }));
    await m.chat.confirmPreview("p1"); // step one lands, the card asks again
    await settle();
    expect(answers).toHaveLength(2);
    answers[1]!("fresh text");
    await settle();
    answers[0]!("old text");
    await settle();
    expect(m.entry().prediction).toBe("fresh text");
  });

  it("a card the backend re-sends as awaiting the phone after its consent timed out is asked about, not left half-closed", async () => {
    const shortExpiry = iso(Date.now() + 1_000);
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: Date.now() < Date.parse(shortExpiry) ? pending({ expiresAt: shortExpiry }) : ended("TimedOut"), result: null })),
    });
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    const m = await mountChat(consent, events);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt: shortExpiry }) }));
    await m.chat.confirmPreview("p1");
    await advance(12_000); // past the consent's expiry and the grace: the backend says it timed out
    expect(m.entry().preview.status).toBe("Expired");
    const polls = consent.poll.mock.calls.length;
    events.length = 0;
    events.push({ type: "preview_card", preview: preview("AwaitingApproval") }); // the backend still says it is waiting
    await m.chat.send("again");
    await settle();
    expect(consent.poll.mock.calls.length).toBeGreaterThan(polls);
  });

  it("an error in our own handling of a stream event is not treated as a broken stream: no second stream, the card is closed", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Approved"));
        yield done(result("submitted", { txIds: ["TX"] }));
      }),
    });
    let calls = 0;
    const onConfirmed = vi.fn();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }], {
      onConfirmed,
      onEvent: vi.fn(() => {
        if (++calls > 1) throw new Error("subscriber broke"); // the first call is the earlier preview card
      }),
    });
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await advance(60_000);
    expect(consent.stream).toHaveBeenCalledTimes(1);
    expect(consent.poll).not.toHaveBeenCalled();
    expect(onConfirmed).toHaveBeenCalledTimes(2); // once at confirm, once for the submitted result: never applied twice
    expect(m.entry().preview.status).not.toBe("AwaitingApproval");
  });

  it("a card that comes back from a refusal asks for a new prediction", async () => {
    const consent = fakeConsent({ prediction: vi.fn(async () => "Text") });
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    const m = await mountChat(consent, events);
    wrapper = m.wrapper;
    expect(consent.prediction).toHaveBeenCalledTimes(1);
    events.length = 0;
    events.push({ type: "preview_card", preview: preview("AwaitingApproval") }, { type: "preview_card", preview: preview() });
    await m.chat.send("again");
    await settle();
    expect(consent.prediction).toHaveBeenCalledTimes(2);
  });

  it("a replayed pending status does not revive a card that has already ended", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Denied"));
        yield done(result("failed"));
      }),
    });
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    const m = await mountChat(consent, events);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe("Cancelled");
    events.length = 0;
    events.push({ type: "consent_status", consent: pending() });
    await m.chat.send("replay");
    await settle();
    expect(m.entry().consent!.state).toBe("Denied");
    expect(m.entry().consent!.bindingCode).toBeNull();
  });

  it("a confirm answer that carries an already ended consent closes the card at once", async () => {
    const consent = fakeConsent();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: { previewId: "p1", stepId: "s1", state: "Denied", bindingCode: CODE } }));
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe("Cancelled");
    expect(m.entry().consent!.bindingCode).toBeNull();
    expect(consent.stream).not.toHaveBeenCalled();
  });

  it("a named reason keeps its own wording after an earlier step landed", async () => {
    const twoSteps = preview("AwaitingConfirmation", {
      steps: [
        { stepId: "s1", index: 0, title: "One", status: "Completed", groupHash: "H1", transactionId: "TX1" },
        { stepId: "s2", index: 1, title: "Two", status: "AwaitingConfirmation", groupHash: "H2" },
      ],
    });
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status({ ...ended("Approved"), stepId: "s2" });
        yield done(result("failed", { errorCode: "resume_failed" }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: twoSteps }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ stepId: "s2" }) }));
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().note).toContain("could not be used");
    expect(m.entry().note).not.toContain("was not approved");
  });

  // "Nothing was submitted" and "ask for a fresh preview" are about the whole action: wrong once step 1 is on chain.
  describe.each([
    ["preview_expired", "The preview expired before the action was finished.", " Nothing was submitted. Ask for a fresh one."],
    ["resume_failed", "The approval could not be used to complete the action.", " Nothing was submitted. Ask for a fresh preview."],
    ["agent_stop", "Backend reason.", " Nothing was signed; ask again."], // a code without a text: the backend's message
    ["code_failed", "The binding code was entered wrongly too many times on your phone.", " Nothing was signed."],
    ["submit_failed", "The signed transaction could not be submitted, so nothing moved.", " Ask for a fresh preview to try again."],
  ])("a step that ends with %s", (errorCode, reason, rest) => {
    const failed = () => result("failed", { errorCode, message: "Backend reason. Nothing was signed; ask again." });
    const steps = (first: ActionPreviewStatus) => preview("AwaitingConfirmation", {
      steps: [
        { stepId: "s1", index: 0, title: "One", status: first, groupHash: "H1", transactionId: "TX1" },
        { stepId: "s2", index: 1, title: "Two", status: "AwaitingConfirmation", groupHash: "H2" },
      ],
    });
    /** The end of step 2 as the approval's outcome, or found by reconcile after the answer to the confirm was lost. */
    async function end(path: string, p: ActionPreview, stepId: string) {
      const consent = fakeConsent({
        stream: vi.fn(async function* () {
          yield status({ ...ended("Approved"), stepId });
          yield done(failed());
        }),
      });
      const confirm = vi.fn(async () => (path === "consent" ? result("consent_pending", { consent: pending({ stepId }) }) : Promise.reject(new Error("offline"))));
      const m = await mountChat(consent, [{ type: "preview_card", preview: p }], { previews: { confirm, reconcile: vi.fn(async (_id: string, hash: string) => (hash === "H1" ? result("in_progress") : failed())) } });
      wrapper = m.wrapper;
      await m.chat.confirmPreview("p1");
      await settle();
      return m.entry();
    }

    it.each([["consent", "Completed"], ["reconcile", "Completed"], ["consent", "Submitted"], ["reconcile", "Submitted"]] as const)("(%s) says only that about step 2 when step 1 is %s", async (path, first) => {
      const e = await end(path, steps(first), "s2");
      expect(isPartial(e.preview)).toBe(first === "Completed");
      expect(e.preview.status).not.toBe("Completed");
      expect(e.preview.steps[0]!.status).toBe(first);
      expect(e.note).toBe(`${reason} This step was not completed. Earlier steps are not affected.`);
    });

    it.each(["consent", "reconcile"])("(%s) keeps the whole text for an action with one step", async (path) => {
      expect((await end(path, preview(), "s1")).note).toBe(reason + rest);
    });
  });

  it("a later step refused at once by the network's answer says it about the step only", async () => {
    const p = preview("AwaitingConfirmation", {
      steps: [
        { stepId: "s1", index: 0, title: "One", status: "Completed", groupHash: "H1", transactionId: "TX1" },
        { stepId: "s2", index: 1, title: "Two", status: "AwaitingConfirmation", groupHash: "H2" },
      ],
    });
    const m = await mountChat(undefined, [{ type: "preview_card", preview: p }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("failed", { errorCode: "submit_failed" }));
    await m.chat.confirmPreview("p1");
    expect(m.entry().note).toBe("The signed transaction could not be submitted, so nothing moved. This step was not completed. Earlier steps are not affected.");
  });

  it("a late status of an earlier round does not close the card that is in a newer round", async () => {
    const newer = iso(Date.now() + 300_000);
    const consent = fakeConsent({
      stream: vi.fn(async function* (_id: string, signal?: AbortSignal) {
        yield status(pending({ expiresAt: newer }));
        await open(signal);
      }),
    });
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    const m = await mountChat(consent, events);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt: newer }) }));
    await m.chat.confirmPreview("p1");
    await settle();
    events.length = 0;
    events.push({ type: "consent_status", consent: { previewId: "p1", stepId: "s1", state: "TimedOut", expiresAt: iso(Date.now() - 100_000) } });
    await m.chat.send("replay");
    await settle();
    expect(m.entry().preview.status).toBe("AwaitingApproval");
    expect(m.entry().consent!.state).toBe("Pending");
  });

  it("stopping the follower while a poll is out, past the deadline, does not close the card", async () => {
    const expiresAt = iso(Date.now() + 1_000);
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
      poll: vi.fn((_id: string, signal?: AbortSignal) => new Promise<ConsentPoll>((_r, rej) => signal?.addEventListener("abort", () => rej(new DOMException("aborted", "AbortError"))))),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt }) }));
    await m.chat.confirmPreview("p1");
    await advance(12_000); // past the deadline, with a poll in flight
    expect(consent.poll).toHaveBeenCalled();
    m.cancelPreview.mockResolvedValueOnce(false);
    await m.chat.cancelPreview("p1"); // aborts the poll; the cancel then fails
    await settle();
    expect(m.entry().preview.status).not.toBe("Expired"); // the abort did not close the card
  });

  it("a last look that gets no answer does not claim that nothing was signed", async () => {
    const expiresAt = iso(Date.now() + 1_000);
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => Promise.reject(new Error("network"))),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt }) }));
    await m.chat.confirmPreview("p1");
    await advance(12_000);
    expect(m.entry().unknown).toBe("HASH-1");
    expect(["Expired", "Failed"]).not.toContain(m.entry().preview.status);
    expect(m.entry().note).toContain("can no longer be followed");
    expect(m.entry().note).not.toContain("Nothing was signed.");
    expect(m.entry().note).not.toContain("fresh preview");
  });

  it("a user's rejection on the phone is recorded as the user's, and a card that moved on stops its follower", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Denied"));
        yield done(result("failed"));
      }),
    });
    const onCancelled = vi.fn();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }], { onCancelled });
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(onCancelled).toHaveBeenCalledWith("p1");

    let aborted = false;
    const live = fakeConsent({
      stream: vi.fn(async function* (_id: string, signal?: AbortSignal) {
        yield status(pending());
        signal?.addEventListener("abort", () => (aborted = true));
        await open(signal);
      }),
    });
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    const m2 = await mountChat(live, events);
    await m2.chat.confirmPreview("p1");
    await settle();
    events.length = 0;
    events.push({ type: "preview_card", preview: preview("Completed") });
    await m2.chat.send("again");
    await settle();
    expect(aborted).toBe(true);
    m2.wrapper.unmount();
  });

  it("an unknown outcome after an earlier step landed keeps its own wording, and is not recorded as the user's cancel", async () => {
    const twoSteps = preview("AwaitingConfirmation", {
      steps: [
        { stepId: "s1", index: 0, title: "One", status: "Completed", groupHash: "H1", transactionId: "TX1" },
        { stepId: "s2", index: 1, title: "Two", status: "AwaitingConfirmation", groupHash: "H2" },
      ],
    });
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("gone", 409);
      }),
    });
    const onCancelled = vi.fn();
    const m = await mountChat(consent, [{ type: "preview_card", preview: twoSteps }], { onCancelled });
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().note).toContain("can no longer be followed");
    expect(m.entry().note).not.toContain("was not approved");
    expect(onCancelled).not.toHaveBeenCalled();
  });

  it("a final status for another step does not close the step the card is waiting on", async () => {
    const consent = fakeConsent();
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    const m = await mountChat(consent, events);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    events.length = 0;
    events.push({ type: "consent_status", consent: { previewId: "p1", stepId: "other-step", state: "Denied" } });
    await m.chat.send("replay");
    await settle();
    expect(m.entry().preview.status).toBe("AwaitingApproval");
    expect(m.entry().consent!.state).toBe("Pending");
  });

  it("a late answer about an earlier round (a poll) does not close the card of the newer round", async () => {
    const newer = iso(Date.now() + 300_000);
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: { ...ended("TimedOut"), expiresAt: iso(Date.now() - 100_000) }, result: result("failed") })),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt: newer }) }));
    await m.chat.confirmPreview("p1");
    await advance(2_000);
    expect(consent.poll).toHaveBeenCalled();
    expect(m.entry().preview.status).toBe("AwaitingApproval");
    expect(m.entry().consent!.state).toBe("Pending");
  });

  it("a card re-sent with another value asks for a new prediction; with the same value it does not", async () => {
    const withValue = (v: string) =>
      preview("AwaitingConfirmation", {
        steps: [{ stepId: "s1", index: 0, title: "Swap", status: "AwaitingConfirmation", groupHash: "H", assets: [{ assetId: "1", symbol: "USDC", amount: "1", decimals: 6, fiatValue: v, fiatCurrency: "EUR" }] }],
      });
    const consent = fakeConsent({ prediction: vi.fn(async () => "Text") });
    const events: ChatEvent[] = [{ type: "preview_card", preview: withValue("10.00") }];
    const m = await mountChat(consent, events);
    wrapper = m.wrapper;
    expect(consent.prediction).toHaveBeenCalledTimes(1);
    await m.chat.send("same");
    expect(consent.prediction).toHaveBeenCalledTimes(1);
    events.length = 0;
    events.push({ type: "preview_card", preview: withValue("5000.00") });
    await m.chat.send("changed");
    await settle();
    expect(consent.prediction).toHaveBeenCalledTimes(2);
    expect(consent.prediction.mock.calls[1]![2]).toBe("5000.00");
  });

  it("a card whose consent already ended (the status came first) closes at once instead of waiting forever", async () => {
    const consent = fakeConsent();
    const m = await mountChat(consent, [
      { type: "consent_status", consent: { previewId: "p1", stepId: "s1", state: "Denied", bindingCode: CODE } },
      { type: "preview_card", preview: preview("AwaitingApproval") },
    ]);
    wrapper = m.wrapper;
    expect(m.entry().preview.status).toBe("Cancelled");
    expect(m.entry().consent!.bindingCode).toBeNull();
    expect(consent.poll).not.toHaveBeenCalled();
    expect(consent.stream).not.toHaveBeenCalled();
  });

  it("a confirm result's consent object is validated like the stream's", () => {
    expect(toConfirmResult({ status: "consent_pending", consent: {} }, 200).consent).toBeNull();
    expect(toConfirmResult({ status: "consent_pending", consent: { previewId: "p", stepId: "s", state: "Bogus" } }, 200).consent).toBeNull();
    expect(toConfirmResult({ status: "consent_pending", consent: { previewId: "p", stepId: "s", state: "Pending" } }, 200).consent).toMatchObject({ state: "Pending" });
  });

  it("a new round announced without a consent to follow ends the waiting instead of leaving the card there", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Denied"));
        yield done(result("consent_pending"));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().unknown).toBe("HASH-1");
    expect(m.entry().note).toContain("can no longer be followed");
  });

  it("failed cancels do not use up the rounds of consent", async () => {
    const consent = fakeConsent();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    for (let i = 0; i < 5; i++) {
      m.cancelPreview.mockResolvedValueOnce(false);
      await m.chat.cancelPreview("p1");
      await settle();
    }
    expect(m.entry().preview.status).toBe("AwaitingApproval");
    expect(m.entry().note).not.toContain("can no longer be followed");
  });

  it("an approval that ends needing the signing scope starts the authorize step", async () => {
    const open = vi.spyOn(window, "open").mockReturnValue(null);
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Approved"));
        yield done(result("scope_required", { reauthorizeScope: "sign" }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().preview.status).toBe("AwaitingScope");
    expect(open).toHaveBeenCalled();
    expect(m.chat.phase.value).toBe("blocked");
  });

  it("the prediction request carries the value when the card states it in EUR, and is asked only once even when it fails", async () => {
    const eur = preview("AwaitingConfirmation", {
      steps: [{ stepId: "s1", index: 0, title: "Swap", status: "AwaitingConfirmation", groupHash: "H", assets: [{ assetId: "1", symbol: "USDC", amount: "100", decimals: 6, fiatValue: "92.50", fiatCurrency: "EUR" }] }],
    });
    const consent = fakeConsent({ prediction: vi.fn(async () => null) });
    const m = await mountChat(consent, [{ type: "preview_card", preview: eur }, { type: "preview_card", preview: eur }]);
    wrapper = m.wrapper;
    expect(consent.prediction).toHaveBeenCalledTimes(1);
    expect(consent.prediction.mock.calls[0]![2]).toBe("92.50");
    expect(previewValueEur(preview())).toBeNull(); // no fiat value
    // Only what is still to be signed counts, and a small amount is rounded up to the cent, never down to zero.
    const eurStep = (id: string, status: ActionPreviewStatus, fiat: string) => ({ stepId: id, index: 0, title: id, status, groupHash: id, assets: [{ assetId: "1", symbol: "A", amount: "1", decimals: 6, fiatValue: fiat, fiatCurrency: "EUR" }] });
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "Completed", "100"), eurStep("b", "AwaitingConfirmation", "100")] })).toBe("100.00");
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "AwaitingConfirmation", "0.004")] })).toBe("0.01");
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "AwaitingConfirmation", "0.000000001")] })).toBe("0.01");
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "AwaitingConfirmation", "0")] })).toBeNull(); // a zero price is an unknown one
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "AwaitingConfirmation", "0.00")] })).toBeNull();
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "AwaitingConfirmation", "1.000000001")] })).toBe("1.01"); // just over a cent boundary rounds up
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "AwaitingConfirmation", "0.3")] })).toBe("0.30"); // no float drift
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "AwaitingConfirmation", "999999999999999.999")] })).toBeNull(); // rounding up would pass 15 digits
    // Confirm acts on one step: the first open one, not the sum of the rest.
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "AwaitingConfirmation", "20"), eurStep("b", "AwaitingConfirmation", "20"), eurStep("c", "AwaitingConfirmation", "500")] })).toBe("20.00");
    expect(previewValueEur({ ...eur, steps: [eurStep("a", "Cancelled", "999"), eurStep("b", "AwaitingConfirmation", "5")] })).toBe("5.00");
    // The step being decided on is the first open one; if it states no asset its value is unknown.
    expect(previewValueEur({ ...eur, steps: [{ stepId: "s0", index: 0, title: "Opt in", status: "AwaitingConfirmation", groupHash: "H0" }, ...eur.steps] })).toBeNull();
    expect(previewValueEur({ ...eur, steps: [{ ...eur.steps[0]!, assets: [{ ...eur.steps[0]!.assets![0]!, fiatCurrency: "USD" }] }] })).toBeNull();
  });

  it("the card shows the prediction as its own line beside the localized one, only while awaiting confirmation", () => {
    const later = mount(ActionPreviewCard, { props: { preview: preview("AwaitingApproval"), prediction: "Probably needs your phone" } });
    expect(later.find("[data-test=prediction]").exists()).toBe(false);
    later.unmount();
    const w = mount(ActionPreviewCard, { props: { preview: preview(), prediction: "Probably needs your phone" } });
    expect(w.get("[data-test=prediction]").text()).toBe("Probably needs your phone");
    expect(w.get("[data-test=phone-line]").text()).toContain("Approval on your phone is expected"); // the localized line stays
    const plain = mount(ActionPreviewCard, { props: { preview: preview() } });
    expect(plain.find("[data-test=prediction]").exists()).toBe(false);
    w.unmount();
    plain.unmount();
  });

  it("a final outcome in the stream is applied even beside a NotRequired consent, and the chat stream can end the consent under a running follower", async () => {
    const consent = fakeConsent({
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: ended("NotRequired"), result: result("landed", { txIds: ["TXN"] }) })),
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await advance(2_000);
    expect(m.entry().preview.status).toBe("Completed");

    // The chat stream says the consent was denied while another card's follower runs.
    const consent2 = fakeConsent({
      stream: vi.fn(async function* (_id: string, signal?: AbortSignal) {
        yield status(pending());
        await open(signal);
      }),
    });
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    const m2 = await mountChat(consent2, events);
    await m2.chat.confirmPreview("p1");
    await settle();
    events.length = 0;
    events.push({ type: "consent_status", consent: { previewId: "p1", stepId: "s1", state: "Denied" } });
    await m2.chat.send("again");
    await settle();
    expect(m2.entry().preview.status).toBe("Cancelled");
    expect(m2.entry().note).toContain("You rejected this on your phone");
    expect(m2.entry().consent!.bindingCode).toBeNull();
    const streams = consent2.stream.mock.calls.length;
    await advance(120_000);
    expect(consent2.stream.mock.calls.length).toBe(streams); // the follower is gone
    m2.wrapper.unmount();
  });
});

// ---- fallback polling ---------------------------------------------------------------------------------------------------

describe("when the stream fails", () => {
  it("polls with 2, 4, 8, 15 second steps, one request at a time, and retries the stream after a minute", async () => {
    let inFlight = 0;
    let maxInFlight = 0;
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => {
        inFlight++;
        maxInFlight = Math.max(maxInFlight, inFlight);
        await new Promise((r) => setTimeout(r, 500)); // a slow answer
        inFlight--;
        return { ok: true, consent: pending(), result: null };
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(consent.stream).toHaveBeenCalledTimes(1);
    expect(consent.poll).not.toHaveBeenCalled();

    await advance(2_000); // first step: 2 s
    expect(consent.poll).toHaveBeenCalledTimes(1);
    await advance(500 + 4_000); // the answer, then 4 s
    expect(consent.poll).toHaveBeenCalledTimes(2);
    await advance(500 + 8_000);
    expect(consent.poll).toHaveBeenCalledTimes(3);
    await advance(500 + 15_000);
    expect(consent.poll).toHaveBeenCalledTimes(4);
    await advance(500 + 15_000); // capped at 15 s
    expect(consent.poll).toHaveBeenCalledTimes(5);
    expect(maxInFlight).toBe(1);

    await advance(30_000); // the minute is over: the stream is tried again
    expect(consent.stream.mock.calls.length).toBeGreaterThanOrEqual(2);
  });

  it("a final answer from a poll ends the follower", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 502);
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: ended("Approved"), result: result("submitted", { txIds: ["TXP"] }) })),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await advance(2_000);
    expect(m.entry().preview.status).toBe("Submitted");
    const polls = consent.poll.mock.calls.length;
    await advance(120_000);
    expect(consent.poll.mock.calls.length).toBe(polls);
  });

  it("a poll that says 409 or 404 ends the follower with a clear note; 401 asks to sign in", async () => {
    for (const [http, text] of [
      [409, "can no longer be followed"],
      [401, "Your session has ended"],
    ] as const) {
      const consent = fakeConsent({
        stream: vi.fn(async function* () {
          throw new TransportError("x", http);
        }),
      });
      const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
      await m.chat.confirmPreview("p1");
      await settle();
      // Neither says what became of the approval, and a Confirm would be refused: the outcome is unknown.
      expect(m.entry().unknown).toBe("HASH-1");
      expect(m.entry().preview.status).not.toBe("AwaitingConfirmation");
      expect(m.entry().note).toContain(text);
      expect(m.entry().needsSignIn).toBe(http === 401);
      expect(consent.poll).not.toHaveBeenCalled();
      m.wrapper.unmount();
    }
  });

  it("a browser clock that runs ahead does not end a consent the backend still calls pending", async () => {
    const expiresAt = iso(Date.now() + 20_000);
    let answer: ConsentPoll = { ok: true, consent: pending({ expiresAt }), result: null };
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => answer),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt }) }));
    await m.chat.confirmPreview("p1");
    await advance(240_000); // minutes past expiry + 10 s by this clock: the phone can still approve
    expect(m.entry().preview.status).toBe("AwaitingApproval");
    expect(m.entry().consent).toMatchObject({ state: "Pending", bindingCode: CODE });
    expect(m.entry().note).toBe("");
    expect(consent.poll.mock.calls.length).toBeLessThan(40); // asked with pauses, not in a tight loop
    answer = { ok: true, consent: ended("TimedOut"), result: null }; // only the backend's answer ends it
    await advance(16_000);
    expect(m.entry().preview.status).toBe("Expired");
    expect(m.entry().consent).toMatchObject({ state: "TimedOut", bindingCode: null });
    expect(m.entry().note).toContain("timed out");
    const polls = consent.poll.mock.calls.length;
    await advance(60_000);
    expect(consent.poll.mock.calls.length).toBe(polls);
  });

  it("an approval given while this clock is already past the deadline is shown", async () => {
    const expiresAt = iso(Date.now() + 5_000);
    let answer: ConsentPoll = { ok: true, consent: pending({ expiresAt }), result: null };
    const consent = fakeConsent({ poll: vi.fn(async (): Promise<ConsentPoll> => answer) });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt }) }));
    await m.chat.confirmPreview("p1");
    await advance(60_000);
    answer = { ok: true, consent: ended("Approved"), result: result("landed", { txIds: ["TXC"] }) };
    await advance(16_000);
    expect(m.entry().preview.status).toBe("Completed");
  });

  it("a consent the backend never ends is not followed for ever, and the card then makes no claim", async () => {
    const expiresAt = iso(Date.now() + 5_000);
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: pending({ expiresAt }), result: null })),
    });
    const reconcile = vi.fn(async () => result("consent_pending", { consent: pending({ expiresAt }) }));
    const confirm = vi.fn(async () => result("consent_pending", { consent: pending({ expiresAt }) }));
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }], { previews: { confirm, reconcile } });
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await advance(12 * 60_000);
    expect(reconcile).not.toHaveBeenCalled(); // it would only be found pending again
    expect(m.entry().unknown).toBe("HASH-1");
    expect(m.entry().note).not.toMatch(/Nothing was signed|fresh preview/);
    const polls = consent.poll.mock.calls.length;
    await advance(600_000);
    expect(consent.poll.mock.calls.length).toBe(polls);
  });

  it("at the deadline the backend gets one last look: an approval finished at the last moment is not reported as a time-out", async () => {
    const expiresAt = iso(Date.now() + 20_000);
    let call = 0;
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> =>
        ++call < 5 ? { ok: true, consent: pending({ expiresAt }), result: null } : { ok: true, consent: ended("Approved"), result: result("submitted", { txIds: ["TXL"] }) },
      ),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt }) }));
    await m.chat.confirmPreview("p1");
    await advance(31_000);
    expect(m.entry().preview.status).toBe("Submitted");
  });

  it("a stream that goes quiet is cut at the consent's deadline", async () => {
    const soon = () => pending({ expiresAt: iso(Date.now() + 20_000) });
    const consent = fakeConsent({
      stream: vi.fn(async function* (_id: string, signal?: AbortSignal) {
        yield status(soon());
        await open(signal); // never ends on its own
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: ended("TimedOut"), result: null })),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: soon() }));
    await m.chat.confirmPreview("p1");
    await advance(31_000);
    expect(m.entry().preview.status).toBe("Expired");
  });

  it("does not poll while the tab has been hidden for more than 30 seconds, and polls once when it is visible again", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt: iso(Date.now() + 600_000) }) }));
    await m.chat.confirmPreview("p1"); // the follower starts here
    Object.defineProperty(document, "visibilityState", { value: "hidden", configurable: true });
    document.dispatchEvent(new Event("visibilitychange"));
    await advance(60_000);
    const whileHidden = consent.poll.mock.calls.length;
    await advance(120_000);
    expect(consent.poll.mock.calls.length).toBe(whileHidden); // nothing more once the pause began
    expect(consent.stream.mock.calls.length).toBe(1); // no stream retry from a hidden tab either
    Object.defineProperty(document, "visibilityState", { value: "visible", configurable: true });
    document.dispatchEvent(new Event("visibilitychange"));
    await settle();
    expect(consent.poll.mock.calls.length).toBe(whileHidden + 1);
  });

  it("a hidden tab still shows the end when the consent's deadline passes", async () => {
    const expiresAt = iso(Date.now() + 100_000);
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: Date.now() < Date.parse(expiresAt) ? pending({ expiresAt }) : ended("TimedOut"), result: null })),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    m.confirm.mockResolvedValueOnce(result("consent_pending", { consent: pending({ expiresAt }) }));
    await m.chat.confirmPreview("p1");
    Object.defineProperty(document, "visibilityState", { value: "hidden", configurable: true });
    document.dispatchEvent(new Event("visibilitychange"));
    await advance(125_000); // past the expiry and the grace
    expect(m.entry().preview.status).toBe("Expired");
  });
});

// ---- stopping ---------------------------------------------------------------------------------------------------------------

// BCHAT-059: an approval was used, but its outcome did not reach this tab.
describe("an approved action whose outcome is not known", () => {
  /** The first stream drops while the backend submits; every later answer is an approval without a result. */
  function dropped(expiresAt: string) {
    const approved = { ...ended("Approved"), expiresAt };
    let streams = 0;
    return fakeConsent({
      stream: vi.fn(async function* () {
        yield status(streams++ ? approved : pending({ expiresAt }));
      }),
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: approved, result: null })),
    });
  }
  /** Confirms an action that needs the phone, whose consent ends at `expiresAt` by this browser's clock. */
  async function confirmWith(consent: Fake, expiresAt: string, reconcile?: (...a: unknown[]) => Promise<ConfirmResult>, onEvent = vi.fn()) {
    const confirm = vi.fn(async () => result("consent_pending", { consent: pending({ expiresAt }) }));
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }], { onEvent, previews: { confirm, ...(reconcile ? { reconcile } : {}) } });
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    return m;
  }

  it("is never shown as failed, and never invites a fresh preview", async () => {
    const expiresAt = iso(Date.now() + 300_000);
    const onEvent = vi.fn();
    const m = await confirmWith(dropped(expiresAt), expiresAt, undefined, onEvent);
    await advance(330_000);
    expect(m.entry().preview.status).not.toBe("Failed");
    expect(m.entry().unknown).toBe("HASH-1");
    expect(m.entry().note).toContain("not known whether the action went through");
    expect(m.entry().note).toContain("latest transactions in your wallet");
    expect(m.entry().note).not.toMatch(/fresh preview|Nothing (was|is) signed/);
    const shown = onEvent.mock.calls.map(([e]) => (e.type === "preview_card" ? e.preview.status : ""));
    expect(shown).not.toContain("Failed");
    expect(shown).not.toContain("Expired");
  });

  it("is asked about, and the receipt appears when the transaction landed", async () => {
    const expiresAt = iso(Date.now() + 300_000);
    const answers = [result("in_progress"), result("submitted", { txIds: ["TX7"] }), result("submitted", { txIds: ["TX7"] }), result("landed", { txIds: ["TX7"] })];
    const reconcile = vi.fn(async () => answers.shift()!);
    const m = await confirmWith(dropped(expiresAt), expiresAt, reconcile);
    await advance(311_000);
    expect(reconcile).toHaveBeenCalledWith("p1", "HASH-1", expect.any(AbortSignal));
    expect(m.entry().unknown).toBe("HASH-1"); // in_progress is not an outcome
    await advance(6_000);
    expect(m.entry().preview).toMatchObject({ status: "Submitted", steps: [{ status: "Submitted", transactionId: "TX7" }] });
    expect(m.entry().unknown).toBeNull();
    expect(m.entry().note).toBe("");
    await advance(30_000);
    expect(m.entry().preview.status).toBe("Completed");
    const asked = reconcile.mock.calls.length;
    await advance(600_000);
    expect(reconcile).toHaveBeenCalledTimes(asked);
  });

  it("a browser clock that runs ahead: the last poll comes before the backend reports the submitted transaction", async () => {
    // The consent ends in 5 s by this clock, but not by the server's: it still answers "approved" without a result.
    const expiresAt = iso(Date.now() + 5_000);
    const reconcile = vi.fn(async () => result("submitted", { txIds: ["TX8"] }));
    const m = await confirmWith(dropped(expiresAt), expiresAt, reconcile);
    await advance(16_000);
    expect(m.entry().preview.status).toBe("Submitted");
    expect(m.entry().note).toBe("");
  });

  it("a result that cannot be read is not a failure", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(ended("Approved"));
        yield done(toConfirmResult({}, 200));
      }),
    });
    const m = await confirmWith(consent, iso(Date.now() + 300_000));
    await settle();
    expect(m.entry().unknown).toBe("HASH-1");
    expect(m.entry().preview.status).not.toBe("Failed");
  });

  it("an earlier step that landed keeps its status", async () => {
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("gone", 404);
      }),
    });
    const two = preview("AwaitingConfirmation", {
      steps: [
        { stepId: "s0", index: 0, title: "One", status: "Completed", groupHash: "H0", transactionId: "TX0" },
        { stepId: "s1", index: 1, title: "Two", status: "AwaitingConfirmation", groupHash: "H1" },
      ],
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: two }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    expect(m.entry().unknown).toBe("H1");
    expect(m.entry().preview.steps.map((s) => s.status)).toEqual(["Completed", "Signing"]);
  });

  it("a backend that keeps asking for the phone does not keep the widget going round", async () => {
    const expiresAt = iso(Date.now() - 60_000); // over by this clock: the last look comes at once, and it fails
    const consent = fakeConsent({ poll: vi.fn(async (): Promise<ConsentPoll> => Promise.reject(new Error("down"))) });
    const reconcile = vi.fn(async () => result("consent_pending", { consent: pending({ expiresAt }) }));
    const m = await confirmWith(consent, expiresAt, reconcile);
    await advance(600_000);
    expect(reconcile.mock.calls.length).toBeLessThanOrEqual(4);
    expect(m.entry().unknown).toBe("HASH-1");
  });
});

describe("the follower stops", () => {
  const failing = () =>
    fakeConsent({
      stream: vi.fn(async function* () {
        throw new TransportError("down", 503);
      }),
    });
  const quiet = async (consent: Fake) => {
    const polls = consent.poll.mock.calls.length;
    const streams = consent.stream.mock.calls.length;
    await advance(180_000);
    expect(consent.poll.mock.calls.length).toBe(polls);
    expect(consent.stream.mock.calls.length).toBe(streams);
  };

  it("on dispose", async () => {
    const consent = failing();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    await m.chat.confirmPreview("p1");
    await advance(3_000);
    m.wrapper.unmount();
    await quiet(consent);
  });

  it("on conversation reset (sign-out)", async () => {
    const consent = failing();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await advance(3_000);
    m.chat.resetConversation();
    await quiet(consent);
  });

  describe("when another user signs in while something of the previous one is still being asked", () => {
    const lostConfirm = vi.fn(async () => Promise.reject(new Error("offline")));
    const landed = result("landed", { txIds: ["TX-A"] });
    /** Starts one request for the first user's card, switches the user, shows the second one a card, and only then lets the request answer. */
    async function switchDuring(start: (m: Awaited<ReturnType<typeof mountChat>>) => Promise<unknown> | void, late: (gate: Promise<void>, seen: AbortSignal[]) => { consent?: Fake; extra?: Partial<ChatServices> }) {
      let release!: () => void;
      const seen: AbortSignal[] = [];
      const { consent, extra } = late(new Promise<void>((r) => (release = r)), seen);
      const onCancelled = vi.fn();
      const onConfirmResponse = vi.fn();
      let userKey = "key-a";
      const auth = { session: vi.fn(async () => ({ sessionId: userKey, tier: "Authenticated", scopes: [], userKey })), logoutUrl: () => "" } as unknown as ChatServices["auth"];
      const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }], { auth, onCancelled, onConfirmResponse, ...extra });
      wrapper = m.wrapper;
      await m.chat.refreshSession();
      void start(m);
      await advance(5_000);
      userKey = "key-b";
      await m.chat.refreshSession();
      expect(m.chat.messages).toHaveLength(0);
      await m.chat.send("swap"); // the hardest case: the second user's card has the same id
      await settle();
      for (const f of [m.onEvent, m.onConfirmed, onCancelled, onConfirmResponse]) f.mockClear();
      const spoken = m.chat.announcement.value;
      const before = JSON.stringify(m.chat.messages);
      release();
      await advance(600_000);
      expect(JSON.stringify(m.chat.messages)).toBe(before);
      expect(m.chat.announcement.value).toBe(spoken);
      for (const f of [m.onEvent, m.onConfirmed, onCancelled, onConfirmResponse]) expect(f).not.toHaveBeenCalled();
      expect(seen.every((s) => s.aborted)).toBe(true);
      return m;
    }

    it("the outcome of a confirm whose answer was lost", async () => {
      const reconcile = vi.fn();
      await switchDuring((m) => m.chat.confirmPreview("p1"), (gate, seen) => {
        reconcile.mockImplementation(async (_id: string, _hash: string, signal: AbortSignal) => {
          seen.push(signal);
          await gate;
          return landed;
        });
        return { extra: { previews: { confirm: lostConfirm, reconcile } } };
      });
      expect(reconcile).toHaveBeenCalledTimes(1); // and it is not asked again
    });

    it("a poll of the phone approval", async () => {
      const consent = fakeConsent();
      await switchDuring((m) => m.chat.confirmPreview("p1"), (gate, seen) => {
        consent.stream.mockImplementation(async function* () {
          throw new TransportError("down", 503);
        });
        consent.poll.mockImplementation(async (_id, signal) => {
          seen.push(signal!);
          await gate;
          return { ok: true, consent: ended("Approved"), result: landed };
        });
        return { consent };
      });
      expect(consent.poll).toHaveBeenCalledTimes(1);
    });

    it.each(["landed", "consent_pending", "unknown", "failed"])("the confirm itself: %s", async (answer) => {
      const reconcile = vi.fn(async () => landed);
      await switchDuring((m) => m.chat.confirmPreview("p1"), (gate) => ({
        extra: { previews: { confirm: vi.fn(async () => (await gate, result(answer, { consent: answer === "consent_pending" ? pending() : null }))), reconcile } },
      }));
      expect(reconcile).not.toHaveBeenCalled();
    });

    it.each([true, false])("a cancel answered with %s", async (ok) => {
      await switchDuring((m) => m.chat.cancelPreview("p1"), (gate) => ({ extra: { cancelPreview: vi.fn(async () => (await gate, ok)) } }));
    });
  });

  it("when the card's Cancel is pressed, and the open stream is aborted", async () => {
    let aborted = false;
    const consent = fakeConsent({
      stream: vi.fn(async function* (_id: string, signal?: AbortSignal) {
        yield status(pending());
        signal?.addEventListener("abort", () => (aborted = true));
        await open(signal);
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    await m.chat.cancelPreview("p1");
    await settle();
    expect(aborted).toBe(true);
    expect(m.entry().preview.status).toBe("Cancelled");
    expect(m.entry().consent!.bindingCode).toBeNull();
    await quiet(consent);
  });

  it("a failed cancel resumes following", async () => {
    const consent = fakeConsent();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    m.cancelPreview.mockResolvedValueOnce(false);
    await m.chat.cancelPreview("p1");
    await settle();
    expect(consent.stream).toHaveBeenCalledTimes(2); // the stream is opened again
    expect(m.entry().preview.status).toBe("AwaitingApproval");
  });

  it("there is never more than one follower for a preview", async () => {
    const consent = fakeConsent();
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await m.chat.confirmPreview("p1"); // locked or not, no second follower
    await settle();
    expect(consent.stream).toHaveBeenCalledTimes(1);
  });
});

// ---- reload -------------------------------------------------------------------------------------------------------------------

describe("a card that is already waiting for the phone", () => {
  it("re-attaches: one poll first, then the stream", async () => {
    const order: string[] = [];
    const consent = fakeConsent({
      poll: vi.fn(async (): Promise<ConsentPoll> => (order.push("poll"), { ok: true, consent: pending(), result: null })),
      stream: vi.fn(async function* () {
        order.push("stream");
        yield status(pending());
        yield status(ended("Approved"));
        yield done(result("submitted", { txIds: ["TXR"] }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview("AwaitingApproval") }]);
    wrapper = m.wrapper;
    await settle();
    expect(order).toEqual(["poll", "stream"]);
    expect(m.entry().preview.status).toBe("Submitted");
  });

  it("one that is expired by this clock is asked about, and only the backend's answer ends it", async () => {
    const consent = fakeConsent({ poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: ended("TimedOut"), result: null })) });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview("AwaitingApproval", { expiresAt: iso(Date.now() - 60_000) }) }]);
    wrapper = m.wrapper;
    await settle();
    expect(consent.poll).toHaveBeenCalledTimes(1);
    expect(consent.stream).not.toHaveBeenCalled();
    expect(m.entry().preview.status).toBe("Expired");
    expect(m.entry().consent!.state).toBe("TimedOut");
  });

  // The backend maps a confirmed action to "Signing" for the whole card, also while its step waits for the phone.
  it("one sent as Signing whose step waits for the phone is followed too", async () => {
    const consent = fakeConsent();
    const p = preview("Signing");
    const m = await mountChat(consent, [{ type: "preview_card", preview: { ...p, steps: [{ ...p.steps[0]!, status: "AwaitingApproval" }] } }]);
    wrapper = m.wrapper;
    await settle();
    expect(m.entry().preview.status).toBe("AwaitingApproval");
    expect(m.entry().consent).toMatchObject({ bindingCode: CODE });
    expect(consent.stream).toHaveBeenCalledTimes(1);
  });
});

// The same request asked again: the backend sends the card as it is stored, "Signing" while a confirm or an approval is being finished.
describe("a card sent again as Signing", () => {
  const signing: ChatEvent = { type: "preview_card", preview: preview("Signing") };

  it("keeps an unknown outcome unknown, and goes on asking", async () => {
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    const reconcile = vi.fn(async () => result("in_progress"));
    const m = await mountChat(undefined, events, { previews: { confirm: vi.fn(async () => Promise.reject(new Error("offline"))), reconcile } });
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    events.splice(0, 1, signing);
    await m.chat.send("again");
    expect(m.entry().unknown).toBe("HASH-1");
    expect(m.entry().note).toContain("not known whether this action went through");
    reconcile.mockResolvedValue(result("landed", { txIds: ["TX1"] }));
    await advance(6_000);
    expect(m.entry().preview.status).toBe("Completed");
  });

  it("starts asking again when the checks had run out", async () => {
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    const reconcile = vi.fn(async () => result("in_progress"));
    const m = await mountChat(undefined, events, { previews: { confirm: vi.fn(async () => Promise.reject(new Error("offline"))), reconcile } });
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await advance(1_000_000);
    const asked = reconcile.mock.calls.length;
    events.splice(0, 1, signing);
    await m.chat.send("again");
    await settle();
    expect(reconcile.mock.calls.length).toBe(asked + 1);
  });

  it("does not stop a running phone-approval follower", async () => {
    const events: ChatEvent[] = [{ type: "preview_card", preview: preview() }];
    let finish!: () => void;
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(pending());
        await new Promise<void>((r) => (finish = r));
        yield status(ended("Approved"));
        yield done(result("landed", { txIds: ["TX2"] }));
      }),
    });
    const m = await mountChat(consent, events);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    events.splice(0, 1, signing);
    await m.chat.send("again");
    await settle();
    expect(m.entry().preview.status).toBe("AwaitingApproval");
    expect(m.entry().consent).toMatchObject({ bindingCode: CODE });
    finish();
    await settle();
    expect(consent.stream).toHaveBeenCalledTimes(1);
    expect(m.entry().preview.status).toBe("Completed");
  });

  it("found by a widget that follows nothing (another tab, a reload) is asked about", async () => {
    const reconcile = vi.fn(async () => result("landed", { txIds: ["TX3"] }));
    const m = await mountChat(undefined, [signing], { previews: { confirm: vi.fn(), reconcile } });
    wrapper = m.wrapper;
    await settle();
    expect(reconcile).toHaveBeenCalledWith("p1", "HASH-1", expect.any(AbortSignal));
    expect(m.entry().preview.status).toBe("Completed");
  });

  it("a poll that finds the consent already ended finishes the card", async () => {
    const consent = fakeConsent({
      poll: vi.fn(async (): Promise<ConsentPoll> => ({ ok: true, consent: ended("Denied"), result: result("failed") })),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview("AwaitingApproval") }]);
    wrapper = m.wrapper;
    await settle();
    expect(m.entry().preview.status).toBe("Cancelled");
    expect(consent.stream).not.toHaveBeenCalled();
  });

  it("nothing is followed without a consent service", async () => {
    const m = await mountChat(undefined, [{ type: "preview_card", preview: preview("AwaitingApproval") }]);
    wrapper = m.wrapper;
    await settle();
    expect(m.entry().preview.status).toBe("AwaitingApproval");
  });
});

// ---- the binding code -------------------------------------------------------------------------------------------------------------

describe("the binding code", () => {
  it("is never written to storage or the console, and is dropped when the consent ends", async () => {
    const spies = (["log", "info", "warn", "error", "debug"] as const).map((k) => vi.spyOn(console, k).mockImplementation(() => undefined));
    const consent = fakeConsent({
      stream: vi.fn(async function* () {
        yield status(pending());
        yield status(ended("Approved"));
        yield done(result("submitted", { txIds: ["TX"] }));
      }),
    });
    const m = await mountChat(consent, [{ type: "preview_card", preview: preview() }]);
    wrapper = m.wrapper;
    await m.chat.confirmPreview("p1");
    await settle();
    const dump = (s: Storage) => JSON.stringify(Object.fromEntries(Array.from({ length: s.length }, (_, i) => [s.key(i)!, s.getItem(s.key(i)!)])));
    expect(dump(localStorage)).not.toContain(CODE);
    expect(dump(sessionStorage)).not.toContain(CODE);
    for (const s of spies) expect(JSON.stringify(s.mock.calls)).not.toContain(CODE);
    expect(JSON.stringify(m.entry())).not.toContain(CODE);
  });
});

// ---- the transport pieces ------------------------------------------------------------------------------------------------------------

const enc = new TextEncoder();
function sseResponse(chunks: string[], status = 200): Response {
  const body = new ReadableStream<Uint8Array>({
    start(c) {
      for (const ch of chunks) c.enqueue(enc.encode(ch));
      c.close();
    },
  });
  return new Response(body, { status, headers: { "Content-Type": "text/event-stream" } });
}
const json = (o: unknown, init = 200) => new Response(JSON.stringify(o), { status: init, headers: { "Content-Type": "application/json" } });
const cfg = (f: typeof fetch) => ({ backendUrl: "https://api.test", clientKey: "k", fetch: f });
const frame = (name: string, data: unknown) => `event: ${name}\ndata: ${JSON.stringify(data)}\n\n`;

describe("SseParser", () => {
  it("keeps the event name, across chunks and CRLF, and resets it per frame", () => {
    const p = new SseParser();
    const text = `event: consent_status\r\ndata: {"a":1}\r\n\r\ndata: {"b":2}\n\nevent: confirm_result\ndata: x\ndata: y\n\n`;
    const frames = [...p.pushFrames(text.slice(0, 20)), ...p.pushFrames(text.slice(20))];
    expect(frames).toEqual([
      { event: "consent_status", data: '{"a":1}' },
      { event: "", data: '{"b":2}' },
      { event: "confirm_result", data: "x\ny" },
    ]);
  });
  it("push() still returns only the data", () => {
    expect(new SseParser().push("event: e\ndata: d\n\n")).toEqual(["d"]);
  });
});

describe("ConsentClient", () => {
  afterEach(() => vi.useRealTimers());

  it("streams consent_status and confirm_result events and skips junk and unknown events", async () => {
    vi.useRealTimers();
    const f = vi.fn(async () =>
      sseResponse([
        frame("consent_status", { type: "consent_status", consent: { previewId: "p1", stepId: "s1", state: "Pending", bindingCode: CODE } }),
        "event: consent_status\ndata: not json\n\n",
        frame("consent_status", { type: "consent_status", consent: { previewId: "p1", state: "Bogus" } }),
        frame("mystery", { x: 1 }),
        frame("confirm_result", { status: "submitted", message: "", txIds: ["TX1"] }),
        frame("error", { error: "InvalidState", message: "gone" }),
      ]),
    );
    const out: ConsentStreamEvent[] = [];
    for await (const e of new ConsentClient(cfg(f as unknown as typeof fetch)).stream("p 1")) out.push(e);
    expect(out.map((e) => e.kind)).toEqual(["status", "result", "error"]);
    expect(out[1]).toMatchObject({ result: { status: "submitted", txIds: ["TX1"] } });
    const [url, init] = f.mock.calls[0] as unknown as [string, RequestInit];
    expect(url).toBe("https://api.test/chat/previews/p%201/consent/stream");
    expect(init).toMatchObject({ method: "POST", credentials: "include", headers: expect.objectContaining({ "X-Biatec-Chat": "1", Accept: "text/event-stream" }) });
  });

  it("a non-2xx stream answer is a TransportError carrying the status", async () => {
    vi.useRealTimers();
    const c = new ConsentClient(cfg((async () => json({ error: "NotFound" }, 404)) as unknown as typeof fetch));
    await expect(c.stream("p1").next()).rejects.toMatchObject({ status: 404 });
  });

  it("poll returns the consent and the outcome, or the status of a refusal", async () => {
    vi.useRealTimers();
    const ok = new ConsentClient(
      cfg((async () => json({ consent: { previewId: "p1", stepId: "s1", state: "Approved" }, result: { status: "landed", txIds: ["T"] } })) as unknown as typeof fetch),
    );
    expect(await ok.poll("p1")).toMatchObject({ ok: true, consent: { state: "Approved" }, result: { status: "landed", txIds: ["T"] } });
    const gone = new ConsentClient(cfg((async () => json({ error: "NotFound", message: "no" }, 404)) as unknown as typeof fetch));
    expect(await gone.poll("p1")).toEqual({ ok: false, status: 404, message: "no" });
    const bad = new ConsentClient(cfg((async () => json({ consent: { nope: true } })) as unknown as typeof fetch));
    expect(await bad.poll("p1")).toMatchObject({ ok: false });
  });

  it("prediction returns the text, trimmed and bounded, and null on any failure", async () => {
    vi.useRealTimers();
    const text = new ConsentClient(cfg((async () => json({ text: "  Phone approval likely  " })) as unknown as typeof fetch));
    expect(await text.prediction("p1")).toBe("Phone approval likely");
    const seen: string[] = [];
    const withValue = new ConsentClient(cfg((async (u: string) => (seen.push(u), json({ text: "x" }))) as unknown as typeof fetch));
    await withValue.prediction("p1", undefined, "92.50");
    await withValue.prediction("p1", undefined, "9 2; drop");
    expect(seen).toEqual(["https://api.test/chat/previews/p1/consent/prediction?valueEur=92.50", "https://api.test/chat/previews/p1/consent/prediction"]);
    const long = new ConsentClient(cfg((async () => json({ text: "x".repeat(5000) })) as unknown as typeof fetch));
    expect((await long.prediction("p1"))!.length).toBe(300);
    expect(await new ConsentClient(cfg((async () => json({}, 401)) as unknown as typeof fetch)).prediction("p1")).toBeNull();
    expect(await new ConsentClient(cfg((async () => Promise.reject(new Error("net"))) as unknown as typeof fetch)).prediction("p1")).toBeNull();
    expect(await new ConsentClient(cfg((async () => json({ text: 5 })) as unknown as typeof fetch)).prediction("p1")).toBeNull();
  });

  it("toConfirmResult reads errorCode", () => {
    expect(toConfirmResult({ status: "failed", errorCode: "no_active_device", message: "m" }, 200)).toMatchObject({ errorCode: "no_active_device", message: "m" });
    expect(toConfirmResult(null, 401).status).toBe("sign_in_required");
  });
});
