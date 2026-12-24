import { describe, it, expect, afterEach, vi } from "vitest";
import { mount, flushPromises, type VueWrapper } from "@vue/test-utils";
import type { ActionPreview, ActionPreviewStatus, ChatEvent, ConsentStatus, SessionState } from "@biatec/chat-protocol";
import BiatecChatRoot from "../src/components/BiatecChatRoot.vue";
import { sharedCore, type WidgetServices } from "../src/api/core";
import type { ConsentApi, ConsentStreamEvent } from "../src/components/chat/consent";
import { PreviewClient, type ConfirmResult, type PreviewApi } from "../src/components/chat/previews";
import { AuthClient } from "../src/components/chat/auth";
import { resolveOptions } from "../src/options";
import { SESSION_EXPIRED, TransportError } from "../src/transport";

const base = { backendUrl: "https://chat.biatec.io", clientKey: "k" };
const authed: SessionState = {
  sessionId: "s",
  tier: "Authenticated",
  email: "alice@example.com",
  scopes: ["openid"],
  expiresAt: "2030-01-01T00:00:00Z",
};

function preview(status: ActionPreviewStatus = "AwaitingConfirmation", over: Partial<ActionPreview> = {}): ActionPreview {
  return {
    previewId: "p1",
    capability: "swap",
    intent: "Swap 100 USDC for ALGO",
    network: "algorand-testnet",
    genesisId: "testnet-v1.0",
    status,
    expectsAuthenticatorApproval: true,
    expiresAt: new Date(Date.now() + 1800_000).toISOString(),
    steps: [
      {
        stepId: "s1",
        index: 0,
        title: "Swap on pool",
        status,
        groupHash: "HASH-SHOWN",
        assets: [{ assetId: "31566704", symbol: "USDC", amount: "100", decimals: 6 }],
        feeAmount: "0.002 ALGO",
      },
    ],
    ...over,
  };
}
const card = (p: ActionPreview): ChatEvent => ({ type: "preview_card", preview: p });
const result = (status: string, over: Partial<ConfirmResult> = {}): ConfirmResult => ({
  status,
  message: "",
  txIds: [],
  consent: null,
  reauthorizeScope: null,
  raw: { status },
  ...over,
});

function setup(events: ChatEvent[], confirms: ConfirmResult[], extra: Partial<WidgetServices> = {}) {
  const confirm = vi.fn(async (_id: string, _hash: string) => confirms.shift() ?? result("failed"));
  const cancelPreview = vi.fn(async (_id: string, _hash: string) => true);
  const keepalive = { hold: vi.fn(), release: vi.fn() };
  const popup = { location: { href: "" }, closed: false, close: vi.fn() } as unknown as Window;
  const svc: WidgetServices = {
    transport: {
      open: vi.fn(async () => "success" as const),
      retryOnSignIn: vi.fn(async () => true),
      send: vi.fn(async function* () {
        for (const e of events) yield e;
      }),
      dispose: vi.fn(),
    },
    auth: {
      session: vi.fn(async () => authed),
      startLogin: vi.fn(async () => null),
      startElevate: vi.fn(async () => ({ authRequestId: "r1", loginUrl: "https://oidc.example/login" })),
      status: vi.fn(async () => "Complete" as const),
      logoutUrl: vi.fn(() => "https://chat.biatec.io/auth/logout"),
    },
    pollMs: 1,
    timeoutMs: 100,
    openPopup: () => popup,
    previews: { confirm } satisfies PreviewApi,
    cancelPreview,
    keepalive,
    ...extra,
  };
  return { svc, confirm, cancelPreview, keepalive };
}

let root: VueWrapper | null = null;
async function chat(svc: WidgetServices) {
  root = mount(BiatecChatRoot, { props: { options: resolveOptions(base), services: svc }, attachTo: document.body });
  await root.get(".bc-launcher").trigger("click");
  await flushPromises();
  await root.get("textarea").setValue("swap");
  await root.get("[data-testid=send]").trigger("click");
  await flushPromises();
  return root;
}

/** Review, tick the acknowledgement and press Confirm, like the user does. */
async function confirmClick(w: VueWrapper) {
  await w.get("[data-test=review]").trigger("click");
  document.body.querySelector<HTMLInputElement>(".bc-check input")!.click();
  await flushPromises();
  await w.get("[data-test=confirm]").trigger("click");
  await flushPromises();
}

afterEach(() => {
  root?.unmount();
  root = null;
  document.body.innerHTML = "";
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

describe("preview cards in the conversation", () => {
  it("renders a preview_card and updates it in place on a later event for the same preview", async () => {
    const { svc } = setup(
      [card(preview()), { type: "consent_status", consent: { previewId: "p1", stepId: "s1", state: "Pending", bindingCode: "4821" } }, card(preview("Cancelled"))],
      [],
    );
    const w = await chat(svc);
    expect(w.findAll("article.bc-card")).toHaveLength(1);
    expect(w.get("article.bc-card").attributes("data-status")).toBe("cancelled");
    expect(w.text()).toContain("Swap 100 USDC for ALGO");
  });

  it("shows the card while the reply is still streaming only once per previewId across events", async () => {
    const { svc } = setup([card(preview()), card(preview())], []);
    const w = await chat(svc);
    expect(w.findAll("article.bc-card")).toHaveLength(1);
    expect(w.find("[data-test=confirm]").exists()).toBe(true);
  });

  it("confirm posts the shown group hash, locks while in flight, and landed shows the receipt", async () => {
    let release!: (r: ConfirmResult) => void;
    const { svc, confirm } = setup([card(preview())], []);
    confirm.mockImplementationOnce(() => new Promise<ConfirmResult>((r) => (release = r)));
    const w = await chat(svc);
    await confirmClick(w);
    expect(confirm).toHaveBeenCalledWith("p1", "HASH-SHOWN");
    expect(w.get("[data-test=confirm]").attributes("disabled")).toBeDefined();
    release(result("landed", { txIds: ["TX123"] }));
    await flushPromises();
    expect(w.find("[data-test=confirm]").exists()).toBe(false);
    expect(w.get("[data-test=tx-id]").text()).toBe("TX123");
    expect(w.get("article.bc-card").attributes("aria-label")).toBe("Receipt");
    // Activity shows the confirmation.
    expect(sharedCore()!.activity.entries.some((e) => e.title === "confirmed")).toBe(true);
  });

  it("confirming one step of a multi-step preview settles only that step and keeps the card open", async () => {
    const two = preview("AwaitingConfirmation", {
      steps: [
        { ...preview().steps[0]!, stepId: "s1", index: 0, groupHash: "H1" },
        { ...preview().steps[0]!, stepId: "s2", index: 1, groupHash: "H2" },
      ],
    });
    const { svc, confirm } = setup([card(two)], [result("landed", { txIds: ["TX1"] }), result("landed", { txIds: ["TX2"] })]);
    const w = await chat(svc);
    await confirmClick(w);
    expect(confirm).toHaveBeenLastCalledWith("p1", "H1");
    expect(w.get("article.bc-card").attributes("data-status")).toBe("awaitingConfirmation");
    expect(w.find("[data-test=review]").exists()).toBe(true);
    expect(w.text()).not.toContain("TX2");
    await confirmClick(w);
    expect(confirm).toHaveBeenLastCalledWith("p1", "H2");
    expect(w.get("article.bc-card").attributes("aria-label")).toBe("Receipt");
    expect(w.text()).toContain("TX1");
    expect(w.text()).toContain("TX2");
  });

  // The second step of a transfer or a safe creation is only planned: it is built after the first one has landed, and has no hash until then.
  describe("a step that is not built yet", () => {
    const planned = () =>
      preview("AwaitingConfirmation", {
        steps: [
          { ...preview().steps[0]!, stepId: "s1", index: 0, title: "Opt in", groupHash: "H1", assets: [] },
          { ...preview().steps[0]!, stepId: "p1:1", index: 1, title: "Send 5 USDC", groupHash: "" },
        ],
      });

    it.each([
      ["submitted", "after the previous one has completed"],
      ["landed", "The previous step is done"],
    ])("is not offered for confirmation after step 1 %s; the card says what happens next", async (status, text) => {
      const { svc, confirm } = setup([card(planned())], [result(status, { txIds: ["TX1"] })]);
      const reconcile = vi.fn(async (_id: string, _hash: string) => result("submitted", { txIds: ["TX1"] }));
      svc.previews = { confirm, reconcile };
      const w = await chat(svc);
      expect(w.text()).toContain("Not prepared yet"); // from the start, for step 2 only
      await confirmClick(w);
      expect(w.find("[data-test=confirm]").exists()).toBe(false);
      expect(w.find("[data-test=review]").exists()).toBe(false);
      expect(w.findAll("button").some((b) => b.text() === "Cancel")).toBe(false);
      expect(w.get("[data-test=next-step]").text()).toContain(text);
      expect(w.text()).not.toContain("This preview has expired");
      expect(w.find("[data-testid=check-outcome]").exists()).toBe(status === "submitted");
      expect(confirm).toHaveBeenCalledTimes(1);
      expect(reconcile.mock.calls.every(([, hash]) => hash === "H1")).toBe(true);
    });

    it("never gets step 1's landing: step 2 stays planned, and is confirmed once the backend has built it", async () => {
      const events = [card(planned())];
      const { svc, confirm } = setup(events, [result("submitted", { txIds: ["TX1"] }), result("landed", { txIds: ["TX2"] })]);
      svc.previews = { confirm, reconcile: vi.fn(async () => result("landed", { txIds: ["TX1"] })) };
      const w = await chat(svc);
      await confirmClick(w);
      await w.get("[data-testid=check-outcome]").trigger("click");
      await vi.waitFor(() => expect(w.get("[data-test=next-step]").text()).toContain("The previous step is done"));
      const rows = w.findAll(".bc-step");
      expect(rows[0]!.attributes("data-status")).toBe("completed");
      expect(rows[1]!.attributes("data-status")).toBe("awaitingConfirmation");
      expect(rows[1]!.text()).not.toContain("TX1");

      const p = planned();
      events.splice(0, 1, card({ ...p, steps: [{ ...p.steps[0]!, status: "Completed", transactionId: "TX1" }, { ...p.steps[1]!, stepId: "s2", groupHash: "H2" }] }));
      await w.get("textarea").setValue("continue");
      await w.get("[data-testid=send]").trigger("click");
      await flushPromises();
      expect(w.find("[data-test=next-step]").exists()).toBe(false);
      await confirmClick(w);
      expect(confirm).toHaveBeenLastCalledWith("p1", "H2");
      expect(w.get("article.bc-card").attributes("aria-label")).toBe("Receipt");
    });

    describe("after a step that was approved on the phone", () => {
      const start = Date.now(); // one expiry per consent, as the backend stores it: a later one would be another round
      const consent = (stepId: string, state: ConsentStatus["state"] = "Pending"): ConsentStatus => ({
        previewId: "p1", stepId, state, bindingCode: stepId === "s1" ? "1111" : "2222", expiresAt: new Date(start + (stepId === "s1" ? 300_000 : 360_000)).toISOString(),
      });
      /** Both confirms ask for the phone; `ends` holds how each approval ends, released by `answer()`. */
      async function byPhone(ends: ConsentStreamEvent[][]) {
        const events = [card(planned())];
        const { svc, confirm } = setup(events, [result("consent_pending", { consent: consent("s1") }), result("consent_pending", { consent: consent("s2") })]);
        let answer = () => {};
        const stream = vi.fn(async function* () {
          const mine = ends.shift()!;
          await new Promise<void>((r) => (answer = r));
          yield* mine;
        });
        svc.consent = { stream, poll: vi.fn(), prediction: vi.fn(async () => null) } as unknown as ConsentApi;
        const w = await chat(svc);
        await confirmClick(w);
        expect(w.get("[data-test=binding-code]").text()).toBe("1111");
        const end = async () => {
          answer();
          await flushPromises();
        };
        const next = async (e: ChatEvent[]) => {
          events.splice(0, events.length, ...e);
          await w.get("textarea").setValue("continue");
          await w.get("[data-testid=send]").trigger("click");
          await flushPromises();
        };
        return { w, confirm, end, next };
      }
      const approved = (stepId: string, tx: string): ConsentStreamEvent[] => [
        { kind: "status", consent: consent(stepId, "Approved") },
        { kind: "result", result: result("landed", { txIds: [tx] }) },
      ];
      const built = () => {
        const p = planned();
        return card({ ...p, steps: [{ ...p.steps[0]!, status: "Completed", transactionId: "TX1" }, { ...p.steps[1]!, stepId: "s2", groupHash: "H2" }] });
      };

      it("the next step is announced as planned, then reviewed, confirmed and approved on the phone too", async () => {
        const { w, confirm, end, next } = await byPhone([approved("s1", "TX1"), approved("s2", "TX2")]);
        await end();
        expect(w.get("[data-test=next-step]").text()).toContain("The previous step is done");
        expect(w.find("[data-test=consent]").exists()).toBe(false);

        // A status of step 1 that comes late, with the card of step 2, changes nothing about step 2.
        await next([built(), { type: "consent_status", consent: consent("s1", "Approved") }]);
        expect(w.find("[data-test=next-step]").exists()).toBe(false);
        expect(w.findAll("button").some((b) => b.text() === "Cancel")).toBe(true);
        await confirmClick(w);
        expect(confirm).toHaveBeenLastCalledWith("p1", "H2");
        expect(w.get("[data-test=binding-code]").text()).toBe("2222");
        await end();
        expect(w.get("article.bc-card").attributes("aria-label")).toBe("Receipt");
        expect(w.text()).toContain("TX1");
        expect(w.text()).toContain("TX2");
      });

      it.each([
        ["Denied", "rejected", "You rejected this on your phone"],
        ["TimedOut", "timedOut", "The approval timed out"],
      ] as const)("step 1 %s ends the whole card with its reason, and offers no next step", async (state, key, note) => {
        const { w, end } = await byPhone([[{ kind: "status", consent: consent("s1", state) }]]);
        await end();
        expect(w.get("article.bc-card").attributes("data-status")).toBe(key);
        expect(w.get(".bc-preview-note").text()).toContain(note);
        expect(w.find("[data-test=next-step]").exists()).toBe(false);
        expect(w.find("[data-test=review]").exists()).toBe(false);
      });
    });

    it("a card the backend sends between the two steps is not a receipt of an open submission", async () => {
      const p = planned();
      const { svc } = setup([card({ ...p, status: "Submitted", steps: [{ ...p.steps[0]!, status: "Completed", transactionId: "TX1" }, p.steps[1]!] })], []);
      const w = await chat(svc);
      expect(w.get("[data-test=next-step]").text()).toContain("The previous step is done");
      expect(w.find("[data-testid=check-outcome]").exists()).toBe(false);
    });
  });

  it("a double click on Cancel posts one cancel", async () => {
    const { svc, cancelPreview } = setup([card(preview())], []);
    let release!: (v: boolean) => void;
    cancelPreview.mockImplementationOnce(() => new Promise<boolean>((r) => (release = r)));
    const w = await chat(svc);
    const cancel = w.findAll("button").find((b) => b.text() === "Cancel")!;
    await cancel.trigger("click");
    await cancel.trigger("click");
    release(true);
    await flushPromises();
    expect(cancelPreview).toHaveBeenCalledTimes(1);
    expect(w.find(".bc-preview-note").exists()).toBe(false);
    expect(w.get("article.bc-card").attributes("data-status")).toBe("cancelled");
  });

  it("submitted also shows the receipt", async () => {
    const { svc } = setup([card(preview())], [result("submitted", { txIds: ["TX9"] })]);
    const w = await chat(svc);
    await confirmClick(w);
    expect(w.get("[data-test=tx-id]").text()).toBe("TX9");
  });

  it("consent_pending shows the phone state with the binding code", async () => {
    const { svc } = setup(
      [card(preview())],
      [result("consent_pending", { consent: { previewId: "p1", stepId: "s1", state: "Pending", bindingCode: "4821" } })],
    );
    const w = await chat(svc);
    await confirmClick(w);
    expect(w.find("[data-test=consent]").exists()).toBe(true);
    expect(w.get("[data-test=binding-code]").text()).toBe("4821");
  });

  it("scope_required opens the elevate popup and retries the confirm once it completes", async () => {
    const { svc, confirm } = setup([card(preview())], [result("scope_required", { reauthorizeScope: "sign" }), result("landed", { txIds: ["T1"] })]);
    const w = await chat(svc);
    await confirmClick(w);
    await vi.waitFor(() => expect(confirm).toHaveBeenCalledTimes(2));
    await flushPromises();
    expect(svc.auth.startElevate).toHaveBeenCalledWith("sign");
    expect(w.get("[data-test=tx-id]").text()).toBe("T1");
  });

  it("scope_required retries only once", async () => {
    const { svc, confirm } = setup([card(preview())], [result("scope_required"), result("scope_required"), result("scope_required")]);
    const w = await chat(svc);
    await confirmClick(w);
    // The retry runs after the elevate popup is polled on a real timer, so wait for it instead of one flush.
    await vi.waitFor(() => expect(confirm).toHaveBeenCalledTimes(2));
    await vi.waitFor(() => expect(w.find("[data-test=scope]").exists()).toBe(true));
    // And it never retries a second time.
    await new Promise((r) => setTimeout(r, 50));
    await flushPromises();
    expect(confirm).toHaveBeenCalledTimes(2);
  });

  it.each([
    ["agent_paused", "refusal-resume"],
    ["agent_analyze_only", "refusal-change-mode"],
  ])("%s shows the refusal with its way out and no Activity confirmation", async (code, button) => {
    const { svc } = setup([card(preview())], [result(code)]);
    const w = await chat(svc);
    await confirmClick(w);
    expect(w.get("[data-testid=agent-refusal]").attributes("data-code")).toBe(code);
    expect(w.find(`[data-testid=${button}]`).exists()).toBe(true);
    expect(sharedCore()!.activity.entries.some((e) => e.title === "confirmed")).toBe(false);
    // The card stays open: nothing was confirmed.
    expect(w.find("[data-test=confirm]").exists()).toBe(true);
  });

  it("sign_in_required, sign_in_unavailable and failed show a note and unlock Confirm", async () => {
    for (const [status, text] of [
      ["sign_in_required", "Sign in again"],
      ["sign_in_unavailable", "Signing is not available"],
      ["failed", "Pool moved"],
    ] as const) {
      const { svc } = setup([card(preview())], [result(status, { message: "Pool moved" })]);
      const w = await chat(svc);
      await confirmClick(w);
      expect(w.get(".bc-preview-note").text()).toContain(text);
      expect(w.get("[data-test=confirm]").attributes("disabled")).toBeUndefined();
      w.unmount();
      root = null;
      document.body.innerHTML = "";
    }
  });

  // BCHAT-060: no answer, or a proxy's error page, says nothing about whether the action was signed.
  it.each([
    ["a network error", () => Promise.reject(new TypeError("connection reset"))],
    ["a proxy timeout page", async () => new Response("<html>", { status: 504 })],
    ["a server error without our body", async () => new Response(JSON.stringify({ title: "error", status: 500 }), { status: 500 })],
    ["an answer that was cut off", async () => new Response('{"status":"lan', { status: 200 })],
  ])("%s on confirm is shown as an unknown outcome, with no Confirm", async (_name, reply) => {
    const { svc } = setup([card(preview())], []);
    svc.previews = new PreviewClient({ ...base, fetch: (async (u: string) => (u.endsWith("/confirm") ? reply() : new Response("{}", { status: 404 }))) as unknown as typeof fetch });
    const w = await chat(svc);
    await confirmClick(w);
    const note = w.get(".bc-preview-note").text();
    expect(note).toContain("not known whether this action went through");
    expect(note).toContain("latest transactions in your wallet");
    expect(note).not.toMatch(/Nothing was signed|try again|fresh preview/);
    expect(w.get("article.bc-card").attributes("data-status")).toBe("unknown");
    expect(w.get("article.bc-card").text()).toContain("Outcome not known");
    expect(w.find("[data-test=confirm]").exists()).toBe(false);
    expect(w.find("[data-testid=check-outcome]").exists()).toBe(true);
    expect(sharedCore()!.activity.entries.some((e) => e.title === "confirmed")).toBe(false);
  });

  describe("after a confirm whose answer was lost", () => {
    async function lost(...answers: (ConfirmResult | Error)[]) {
      const s = setup([card(preview())], []);
      s.confirm.mockRejectedValueOnce(new Error("offline"));
      const reconcile = vi.fn(async (_id: string, _hash: string) => {
        const a = answers.shift() ?? new Error("offline");
        if (a instanceof Error) throw a;
        return a;
      });
      s.svc.previews = { confirm: s.confirm, reconcile };
      const w = await chat(s.svc);
      await confirmClick(w);
      await vi.waitFor(() => expect(reconcile).toHaveBeenCalled());
      await flushPromises();
      return { ...s, w, reconcile };
    }

    it("landed shows the receipt, and Activity logs the confirmation", async () => {
      const { w, reconcile } = await lost(result("landed", { txIds: ["TX5"] }));
      expect(reconcile.mock.calls[0]!.slice(0, 2)).toEqual(["p1", "HASH-SHOWN"]);
      expect(w.get("[data-test=tx-id]").text()).toBe("TX5");
      expect(w.find(".bc-preview-note").exists()).toBe(false);
      expect(sharedCore()!.activity.entries.some((e) => e.title === "confirmed")).toBe(true);
    });

    it("a confirm that never arrived can be reviewed and confirmed again", async () => {
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      const { w, confirm, reconcile } = await lost(result("awaiting_confirmation"), result("awaiting_confirmation"));
      // One look is not enough: the confirm may still be on its way.
      expect(reconcile).toHaveBeenCalledTimes(1);
      expect(w.get("article.bc-card").attributes("data-status")).toBe("unknown");
      await vi.advanceTimersByTimeAsync(6_500);
      vi.useRealTimers();
      await flushPromises();
      expect(w.get(".bc-preview-note").text()).toContain("nothing was submitted");
      confirm.mockResolvedValueOnce(result("landed", { txIds: ["TX6"] }));
      await confirmClick(w);
      expect(confirm).toHaveBeenCalledTimes(2);
      expect(w.get("[data-test=tx-id]").text()).toBe("TX6");
    });

    it("a consent the user never saw shows its binding code", async () => {
      const { w } = await lost(result("consent_pending", { consent: { previewId: "p1", stepId: "s1", state: "Pending", bindingCode: "4821" } }));
      expect(w.get("[data-test=binding-code]").text()).toBe("4821");
    });

    it("a stored failure closes the card with its reason", async () => {
      const { w } = await lost(result("failed", { errorCode: "expired", message: "x" }));
      expect(w.get("article.bc-card").attributes("data-status")).toBe("failed");
      expect(w.get(".bc-preview-note").text()).toContain("did not go through before it expired");
      expect(w.find("[data-testid=check-outcome]").exists()).toBe(false);
    });

    it.each([
      [result("landed", { txIds: ["TX5"] }), "Swap 100 USDC for ALGO: Completed"],
      [result("failed", { errorCode: "expired" }), "Swap 100 USDC for ALGO: Failed"],
      [result("consent_pending", { consent: { previewId: "p1", stepId: "s1", state: "Pending", bindingCode: "4821" } }), "Swap 100 USDC for ALGO: Waiting for approval on your phone"],
    ])("a screen reader hears how it ended (%#)", async (answer, heard) => {
      const { w } = await lost(answer);
      expect(w.findAll("[aria-live=polite]").map((e) => e.text())).toContain(heard);
    });

    it("a lost session asks to sign in, and still makes no claim", async () => {
      const { w } = await lost(result("sign_in_required"));
      expect(w.get(".bc-preview-note").text()).toContain("cannot be shown here whether this action went through");
      expect(w.find("[data-test=confirm]").exists()).toBe(false);
    });

    it("Check again asks at once", async () => {
      const { w, reconcile } = await lost(new Error("offline"), result("landed", { txIds: ["TX7"] }));
      expect(w.get("article.bc-card").attributes("data-status")).toBe("unknown");
      await w.get("[data-testid=check-outcome]").trigger("click");
      await vi.waitFor(() => expect(w.find("[data-test=tx-id]").exists()).toBe(true));
      expect(reconcile).toHaveBeenCalledTimes(2);
    });
  });

  it("a confirm of a preview that is no longer awaiting confirmation asks what became of it", async () => {
    const { svc, confirm } = setup([card(preview())], [result("error:InvalidState", { message: "The preview is Completed, not awaiting confirmation." })]);
    const reconcile = vi.fn(async () => result("landed", { txIds: ["TX8"] }));
    svc.previews = { confirm, reconcile };
    const w = await chat(svc);
    await confirmClick(w);
    await vi.waitFor(() => expect(w.find("[data-test=tx-id]").exists()).toBe(true));
    expect(w.get("[data-test=tx-id]").text()).toBe("TX8");
  });

  it("a submitted action can be checked, and one that never landed says so", async () => {
    const { svc, confirm } = setup([card(preview())], [result("submitted", { txIds: ["TX9"] })]);
    svc.previews = { confirm, reconcile: vi.fn(async () => result("failed", { errorCode: "expired", txIds: ["TX9"] })) };
    const w = await chat(svc);
    await confirmClick(w);
    expect(w.get("[data-testid=submitted-note]").text()).toContain("may still complete");
    await w.get("[data-testid=check-outcome]").trigger("click");
    await vi.waitFor(() => expect(w.get("article.bc-card").attributes("data-status")).toBe("failed"));
    expect(w.get(".bc-preview-note").text()).toContain("nothing moved");
  });

  it("cancel posts the group hash and the card shows Cancelled", async () => {
    const { svc, cancelPreview } = setup([card(preview())], []);
    const w = await chat(svc);
    const cancel = w.findAll("button").find((b) => b.text() === "Cancel")!;
    await cancel.trigger("click");
    await flushPromises();
    expect(cancelPreview).toHaveBeenCalledWith("p1", "HASH-SHOWN");
    expect(w.get("article.bc-card").attributes("data-status")).toBe("cancelled");
    expect(w.text()).toContain("Cancelled");
  });

  it("cancelling step 2 after step 1 landed keeps step 1 settled", async () => {
    const two = preview("AwaitingConfirmation", {
      steps: [
        { ...preview().steps[0]!, stepId: "s1", index: 0, groupHash: "H1" },
        { ...preview().steps[0]!, stepId: "s2", index: 1, groupHash: "H2" },
      ],
    });
    const { svc, cancelPreview } = setup([card(two)], [result("landed", { txIds: ["TX1"] })]);
    const w = await chat(svc);
    await confirmClick(w);
    const cancel = w.findAll("button").find((b) => b.text() === "Cancel")!;
    await cancel.trigger("click");
    await flushPromises();
    expect(cancelPreview).toHaveBeenCalledWith("p1", "H2");
    expect(w.get("article.bc-card").attributes("data-status")).toBe("partial");
    expect(w.findAll(".bc-step").map((s) => s.attributes("data-status"))).toEqual(["completed", "cancelled"]);
    expect(sharedCore()!.activity.entries.map((e) => e.title).slice(-2)).toEqual(["previewCancelled", "partial"]);
    expect(w.text()).toContain("TX1");
  });

  it("a refused cancel leaves the card open with a note", async () => {
    const { svc, cancelPreview } = setup([card(preview())], []);
    cancelPreview.mockResolvedValueOnce(false);
    const w = await chat(svc);
    await w.findAll("button").find((b) => b.text() === "Cancel")!.trigger("click");
    await flushPromises();
    expect(w.get(".bc-preview-note").text()).toContain("could not be cancelled");
    expect(w.get("article.bc-card").attributes("data-status")).toBe("awaitingConfirmation");
  });

  it("keeps the session alive while a preview is pending and releases it when finished", async () => {
    const { svc, keepalive } = setup([card(preview()), card(preview("Completed"))], []);
    await chat(svc);
    expect(keepalive.hold).toHaveBeenCalledWith("preview:p1");
    expect(keepalive.release).toHaveBeenCalledWith("preview:p1");
  });

  it("holds the keepalive for a pending consent", async () => {
    const { svc, keepalive } = setup([card(preview("AwaitingApproval"))], []);
    await chat(svc);
    expect(keepalive.hold).toHaveBeenCalledWith("preview:p1");
    expect(keepalive.release).not.toHaveBeenCalled();
  });
});

describe("PreviewClient", () => {
  it("posts { groupHash } with the CSRF and client key headers and parses the ConfirmResponse", async () => {
    const f = vi.fn(async (_u: string, _i: RequestInit) =>
      new Response(JSON.stringify({ status: "scope_required", message: "m", txIds: [], reauthorizeScope: "sign" }), { status: 403 }),
    );
    const c = new PreviewClient({ ...base, fetch: f as unknown as typeof fetch });
    const r = await c.confirm("a b", "H");
    expect(f.mock.calls[0]![0]).toBe("https://chat.biatec.io/chat/previews/a%20b/confirm");
    const init = f.mock.calls[0]![1];
    expect(init.method).toBe("POST");
    expect(init.credentials).toBe("include");
    expect(JSON.parse(init.body as string)).toEqual({ groupHash: "H" });
    expect((init.headers as Record<string, string>)["X-Biatec-Chat"]).toBe("1");
    expect(r.status).toBe("scope_required");
    expect(r.reauthorizeScope).toBe("sign");
  });

  it("reconcile posts the group hash of the step", async () => {
    const f = vi.fn(async (_u: string, _i: RequestInit) => new Response(JSON.stringify({ status: "in_progress", message: "", txIds: [] }), { status: 202 }));
    const r = await new PreviewClient({ ...base, fetch: f as unknown as typeof fetch }).reconcile("a b", "H");
    expect(f.mock.calls[0]![0]).toBe("https://chat.biatec.io/chat/previews/a%20b/reconcile");
    expect(JSON.parse(f.mock.calls[0]![1].body as string)).toEqual({ groupHash: "H" });
    expect(r.status).toBe("in_progress");
  });

  it("maps a bare 401 to sign_in_required and an error body to a failure", async () => {
    const mk = (body: unknown, status: number) =>
      new PreviewClient({ ...base, fetch: (async () => new Response(body === null ? "" : JSON.stringify(body), { status })) as unknown as typeof fetch });
    expect((await mk(null, 401).confirm("p", "h")).status).toBe("sign_in_required");
    const gone = await mk({ error: "Expired", message: "Preview expired." }, 410).confirm("p", "h");
    expect(gone.status).toBe("error:Expired");
    expect(gone.message).toBe("Preview expired.");
    expect((await mk(null, 403).confirm("p", "h")).status).toBe("refused"); // turned away before anything was done
    expect((await mk({ status: "Service Unavailable" }, 503).confirm("p", "h")).status).toBe("unknown");
    expect((await mk({ status: "sign_in_unavailable" }, 503).confirm("p", "h")).status).toBe("sign_in_unavailable");
  });
});

describe("another user signs in (BCHAT-065)", () => {
  const user = (userKey: string, email: string): SessionState => ({ ...authed, userKey, email });
  const alice = user("key-a", "alice@example.com");

  /** Alice has a card whose confirm asks for a new sign-in, an open Activity sheet and an unsent draft; then `next` is what the session says. */
  async function signInAgain(next: SessionState | null, status?: WidgetServices["auth"]["status"], over: Partial<WidgetServices> = {}) {
    const confirms = [result("sign_in_required")];
    let now: SessionState | null = alice;
    const list = vi.fn(async () => [
      { conversationId: `conversation-of-${now?.userKey}`, createdAt: "2026-10-19T10:00:00Z", lastMessageAt: "2026-10-19T10:00:00Z", current: true, evidenceEntries: 1 },
    ]);
    const { svc, keepalive } = setup([{ type: "text_delta", text: "Balance of ALICEADDRESS" }, card(preview())], confirms, {
      retention: { list, evidence: vi.fn(), erase: vi.fn() } as unknown as WidgetServices["retention"],
      ...over,
    });
    svc.auth.session = vi.fn(async () => now);
    svc.auth.startLogin = vi.fn(async () => {
      now = next;
      return { authRequestId: "r1", loginUrl: "https://chat.biatec.io/auth/login" };
    });
    // The first answer comes while the old session is gone and the new cookie is not here yet: not a failure.
    svc.auth.status = status ?? vi.fn(async () => "Complete" as const).mockResolvedValueOnce("Unknown" as never);
    const w = await chat(svc);
    await w.get("[data-testid=activity-toggle]").trigger("click");
    await confirmClick(w);
    await w.get("textarea").setValue("alice's draft");
    list.mockClear();
    await w.get(".bc-preview-note button").trigger("click");
    await vi.waitFor(() => expect(w.find("[data-testid=cancel-sign-in]").exists()).toBe(false));
    await flushPromises();
    return { w, svc, list, keepalive, cookieArrives: (s: SessionState | null) => (now = s) };
  }

  it("shows nothing of the previous user: messages, cards, Activity, conversations, draft", async () => {
    const { w, list, keepalive } = await signInAgain(user("key-b", "bob@example.com"));
    expect(w.findAll(".bc-msg")).toHaveLength(0);
    expect(w.findAll("article.bc-card")).toHaveLength(0);
    expect(w.findAll("[data-testid=activity-entry]")).toHaveLength(0);
    expect(w.get<HTMLTextAreaElement>("textarea").element.value).toBe("");
    expect(w.html()).not.toContain("ALICEADDRESS");
    expect(w.html()).not.toContain("alice@example.com");
    expect(w.html()).toContain("bob@example.com");
    expect(list).toHaveBeenCalled(); // read again for the new user
    expect(keepalive.release.mock.calls.length).toBeGreaterThanOrEqual(keepalive.hold.mock.calls.length);
  });

  it.each([
    ["the backend says it failed", "Failed" as const],
    ["the time to wait ran out", "Pending" as const],
  ])("also when the new cookie arrives late: %s", async (_name, answer) => {
    const { w } = await signInAgain({ ...user("key-b", "bob@example.com"), sessionId: "s-bob" }, async () => answer);
    expect(w.findAll(".bc-msg")).toHaveLength(0);
    expect(w.html()).not.toContain("ALICEADDRESS");
    expect(w.get("[data-testid=announcer]").text()).toContain("bob@example.com");
    expect(w.find(".bc-signin-status").exists()).toBe(false);
  });

  const bob = { ...user("key-b", "bob@example.com"), sessionId: "s-bob" };
  const guest: SessionState = { sessionId: "s-guest", tier: "Anonymous", scopes: [], expiresAt: alice.expiresAt };
  /** What the browser gets from the time the old session is retired until the new cookie arrives. */
  const unauthorized = new AuthClient({ ...base, fetch: (async () => new Response("", { status: 401 })) as unknown as typeof fetch });

  it("waits for a slow callback, also past the overall time: the popup stays open and no guest session is started", async () => {
    const popup = { location: { href: "" }, closed: false, close: vi.fn() };
    let polls = 0;
    let closedEarly = false;
    const { w, svc } = await signInAgain(
      bob,
      async (id) => {
        closedEarly ||= popup.close.mock.calls.length > 0;
        return ++polls < 15 ? unauthorized.status(id) : "Complete";
      },
      { openPopup: () => popup as unknown as Window, timeoutMs: 5, settleMs: 5000 },
    );
    expect(polls).toBe(15);
    expect(closedEarly).toBe(false);
    expect(w.html()).not.toContain("ALICEADDRESS");
    expect(w.get("[data-testid=announcer]").text()).toContain("bob@example.com");
    // On opening, before the popup and after the end; none in between.
    expect(vi.mocked(svc.auth.session)).toHaveBeenCalledTimes(3);
  });

  it("the cookie arrives after the widget gave up: the next message starts without the previous user's transcript", async () => {
    const { w, svc, cookieArrives } = await signInAgain(guest, (id) => unauthorized.status(id), { settleMs: 5 });
    expect(w.get(".bc-signin-status").text()).toContain("did not complete");
    expect(w.html()).toContain("ALICEADDRESS");

    cookieArrives(bob);
    let shownWhenSent = "";
    svc.transport.send = vi.fn(async function* (): AsyncGenerator<ChatEvent> {
      await flushPromises();
      shownWhenSent = w.html();
      yield { type: "text_delta", text: "Hello Bob" };
    });
    await w.get("textarea").setValue("what do I own?");
    await w.get("[data-testid=send]").trigger("click");
    await vi.waitFor(() => expect(w.html()).toContain("Hello Bob"));
    expect(shownWhenSent).toContain("what do I own?");
    expect(shownWhenSent).not.toContain("ALICEADDRESS");
    expect(w.findAll(".bc-msg")).toHaveLength(2);
    expect(w.findAll("article.bc-card")).toHaveLength(0);
  });

  it("polls without an answer after a 401 do not keep the wait open for ever", async () => {
    let polls = 0;
    const { w } = await signInAgain(guest, async (id) => (++polls === 1 ? unauthorized.status(id) : null), { timeoutMs: 5, settleMs: 30 });
    expect(w.get(".bc-signin-status").text()).toContain("did not complete");
    expect(polls).toBeGreaterThan(1);
  });

  it("does not send while it cannot be read who is signed in, and Retry sends the kept text", async () => {
    const { w, svc, cookieArrives } = await signInAgain(guest, (id) => unauthorized.status(id), { settleMs: 5 });
    const send = (svc.transport.send = vi.fn(async function* (): AsyncGenerator<ChatEvent> {
      yield { type: "text_delta", text: "Hello Bob" };
    }));
    cookieArrives(null);
    await w.get("textarea").setValue("what do I own?");
    await w.get("[data-testid=send]").trigger("click");
    await flushPromises();
    expect(send).not.toHaveBeenCalled();
    expect(w.html()).toContain("ALICEADDRESS"); // nothing is lost when it was only the network
    expect(w.html()).toContain("what do I own?");
    expect(w.html()).toContain("Something went wrong");

    cookieArrives(bob); // still not settled: the next attempt asks again
    await w.findAll("[data-testid=retry]").at(-1)!.trigger("click");
    await vi.waitFor(() => expect(w.html()).toContain("Hello Bob"));
    expect(send).toHaveBeenCalledTimes(1);
    expect(w.html()).toContain("what do I own?");
    expect(w.html()).not.toContain("ALICEADDRESS");
  });

  describe("after a sign-in whose success was not seen, while the first user still looks signed in", () => {
    /** The sign-in ended with Alice still shown; `next` is what the session says from then on. */
    async function cancelled(next: SessionState | null) {
      const erase = vi.fn(async () => ({ status: "erased", conversationId: "c2" }));
      const list = vi.fn(async () => []);
      const setAgent = vi.fn(async (agentMode: string, paused: boolean) => ({ agentMode, paused }));
      const r = await signInAgain(alice, async () => "Failed" as const, {
        retention: { list, evidence: vi.fn(), erase } as unknown as WidgetServices["retention"],
        agent: { setAgent, cancelPreview: vi.fn() } as unknown as WidgetServices["agent"],
      });
      expect(r.w.html()).toContain("alice@example.com");
      list.mockClear();
      r.cookieArrives(next);
      return { ...r, erase, list, setAgent, core: sharedCore()! };
    }
    async function eraseClick(w: VueWrapper) {
      await w.get("[data-testid=export-erase]").trigger("click");
      await flushPromises();
      document.body.querySelector<HTMLButtonElement>("[data-testid=erase-confirm-button]")!.click();
      await flushPromises();
    }

    it("Retry does not send the previous user's message for another user", async () => {
      const { w, svc } = await cancelled(bob);
      const send = (svc.transport.send = vi.fn(async function* (): AsyncGenerator<ChatEvent> {}));
      await w.get("[data-testid=retry]").trigger("click");
      await flushPromises();
      expect(send).not.toHaveBeenCalled();
      expect(w.findAll(".bc-msg")).toHaveLength(0);
      expect(w.html()).toContain("bob@example.com");
    });

    it("a session read that was overtaken by a completed sign-in does not bring the previous user back", async () => {
      const { w, svc, core, setAgent } = await cancelled(bob);
      let answer!: (s: SessionState) => void;
      vi.mocked(svc.auth.session).mockImplementationOnce(() => new Promise((r) => (answer = r)));
      const pause = core.agent.pause(); // its read is slow
      await core.chat.refreshSession(); // meanwhile the widget learns of Bob
      answer(alice);
      expect(await pause).toBe(false);
      await flushPromises();
      expect(setAgent).not.toHaveBeenCalled();
      expect(w.html()).toContain("bob@example.com");
      expect(w.html()).not.toContain("alice@example.com");
    });

    it("a session that expired meanwhile is explained, and the message does not run as a guest", async () => {
      const { w, svc } = await cancelled(guest);
      const send = (svc.transport.send = vi.fn(async function* (): AsyncGenerator<ChatEvent> {}));
      await w.get("textarea").setValue("and now?");
      await w.get("[data-testid=send]").trigger("click");
      await flushPromises();
      expect(send).not.toHaveBeenCalled();
      expect(w.find(".bc-signin-card").exists()).toBe(true);
      expect(w.html()).toContain("and now?");
    });

    it("erase never reaches another user's data", async () => {
      const { w, erase } = await cancelled(bob);
      await eraseClick(w);
      expect(erase).not.toHaveBeenCalled();
      expect(document.body.querySelector("[data-testid=erase-confirm]")).toBeNull();
      expect(w.html()).not.toContain("ALICEADDRESS");
      expect(w.html()).toContain("bob@example.com");
    });

    it.each([
      ["a guest session", guest],
      ["no answer", null],
    ])("erase does not run on %s", async (_name, next) => {
      const { w, erase } = await cancelled(next);
      await eraseClick(w);
      expect(erase).not.toHaveBeenCalled();
      expect(w.html()).toContain("ALICEADDRESS");
      if (!next) expect(document.body.querySelector("[data-testid=erase-error]")).not.toBeNull();
    });

    it("erase runs when it is still the same user", async () => {
      const { w, erase } = await cancelled(alice);
      await eraseClick(w);
      expect(erase).toHaveBeenCalledTimes(1);
    });

    it("a mode change is not made for another user, nor when that is not known", async () => {
      const other = await cancelled(bob);
      expect(await other.core.agent.pause()).toBe(false);
      expect(other.setAgent).not.toHaveBeenCalled();
      expect(other.w.html()).not.toContain("ALICEADDRESS");
      other.w.unmount();

      const unread = await cancelled(null);
      expect(await unread.core.agent.pause()).toBe(false);
      expect(unread.setAgent).not.toHaveBeenCalled();
      expect(unread.core.agent.error.value).toBe("agent.saveFailed");
      unread.cookieArrives(alice);
      expect(await unread.core.agent.pause()).toBe(true);
    });

    it("the conversation list is not loaded under the previous user's transcript", async () => {
      const { w, core, list } = await cancelled(bob);
      list.mockImplementation(async () => {
        expect(w.html()).not.toContain("alice@example.com");
        return [];
      });
      await core.retention!.list().catch(() => {});
      await flushPromises();
      expect(list).toHaveBeenCalledTimes(1); // by the view of the new user only
      expect(w.html()).not.toContain("ALICEADDRESS");
    });
  });

  describe("the session cannot be read right after the completed sign-in", () => {
    /** The sign-in is Complete; the reads after it answer in this order, and the last one stays. `first`: what Alice's confirm answers. */
    async function completed(reads: (SessionState | null)[], first: ConfirmResult) {
      const { svc } = setup([{ type: "text_delta", text: "Balance of ALICEADDRESS" }, card(preview())], [first]);
      let started = false;
      svc.auth.session = vi.fn(async () => (!started ? alice : reads.length > 1 ? reads.shift()! : reads[0]!));
      svc.previews!.reconcile = vi.fn(async () => result("in_progress"));
      const w = await chat(svc);
      await confirmClick(w);
      svc.auth.startLogin = vi.fn(async () => ({ authRequestId: "r1", loginUrl: "https://chat.biatec.io/auth/login" }));
      svc.auth.status = vi.fn(async () => ((started = true), "Complete" as const));
      const ok = await sharedCore()!.chat.signIn();
      await flushPromises();
      return { w, ok, svc };
    }
    const lost = () => result("unknown");

    it("one failed read: the same user keeps the card whose outcome is not known", async () => {
      const { w, ok } = await completed([null, null, { ...alice, sessionId: "s-new" }], lost());
      expect(ok).toBe(true);
      expect(w.get("article.bc-card").attributes("data-status")).toBe("unknown");
      expect(w.html()).toContain("ALICEADDRESS");
      expect(w.get("[data-testid=announcer]").text()).toContain("Signed in as");
    });

    it("one failed read, then another user: the chat is cleared without a word about the previous user's action", async () => {
      const { w } = await completed([null, bob], lost());
      expect(w.findAll(".bc-msg")).toHaveLength(0);
      expect(w.html()).toContain("bob@example.com");
    });

    it.each([
      ["whose outcome is not known", lost()],
      ["that was submitted and is not confirmed", result("submitted", { txIds: ["TXALICE"] })],
      ["that waits for the phone", result("consent_pending")],
    ])("no answer at all: the chat is cleared and the user hears about the action %s", async (_name, first) => {
      const { w, svc } = await completed([null], first);
      expect(w.findAll("article.bc-card")).toHaveLength(0);
      for (const secret of ["ALICEADDRESS", "alice@example.com", "TXALICE", "100 USDC"]) expect(w.html()).not.toContain(secret);
      expect(w.findAll(".bc-msg")).toHaveLength(1);
      expect(w.get(".bc-msg").text()).toContain("it is not known whether it went through");
      expect(w.get(".bc-msg").text()).toContain("Look at the latest transactions in your wallet");
      expect(w.get("[data-testid=announcer]").text()).toContain("it is not known whether it went through");
      expect(w.find("[data-testid=retry]").exists()).toBe(false); // there is no message to send again
      expect(vi.mocked(svc.auth.session).mock.calls.length).toBeGreaterThan(3);
    });

    it("no answer at all, and nothing was confirmed: the chat is cleared, and nothing is said about an action", async () => {
      const { w } = await completed([null], result("sign_in_required"));
      expect(w.findAll(".bc-msg")).toHaveLength(0);
      expect(w.html()).not.toContain("ALICEADDRESS");
      expect(w.get("[data-testid=announcer]").text()).toBe("Signed in");
    });
  });

  it.each(["cancelled", "failed"])("a %s sign-in whose session read fails does not make the signed-in user look like a guest", async (end) => {
    let reads = true;
    const { svc } = setup([], []);
    svc.auth.session = vi.fn(async () => (reads ? alice : null));
    svc.auth.startLogin = vi.fn(async () => ({ authRequestId: "r1", loginUrl: "https://chat.biatec.io/auth/login" }));
    svc.auth.status = vi.fn(async () => {
      reads = false;
      if (end === "cancelled") sharedCore()!.chat.cancelSignIn();
      return end === "failed" ? ("Failed" as const) : ("Pending" as const);
    });
    const w = await chat(svc);
    expect(await sharedCore()!.chat.signIn()).toBe(false);
    await flushPromises();
    expect(w.html()).toContain("alice@example.com");
    expect(w.find("[data-testid=sign-out]").exists()).toBe(true);
    expect(w.get("[data-testid=announcer]").text()).not.toContain("Signed in");
  });

  describe("the session cannot be read when a sign-in starts", () => {
    /** `known`: what the widget read when it opened; `now`: what every read after the sign-in button says, the first of them fails. */
    async function start(known: SessionState | null, now: SessionState | null, over: Partial<WidgetServices["auth"]> = {}) {
      const { svc } = setup([], []);
      svc.auth.session = vi.fn(async () => known);
      svc.auth.startLogin = vi.fn(async () => ({ authRequestId: "r1", loginUrl: "https://chat.biatec.io/auth/login" }));
      svc.auth.status = vi.fn(async () => "Failed" as const);
      Object.assign(svc.auth, over);
      const w = await chat(svc);
      vi.mocked(svc.auth.session).mockImplementation(async () => now).mockImplementationOnce(async () => null);
      const ok = await sharedCore()!.chat.signIn();
      await flushPromises();
      return { w, ok };
    }

    it("and the login cannot start: the signed-in user stays signed in, with Sign out", async () => {
      const { w, ok } = await start(alice, null, { startLogin: vi.fn(async () => null) });
      expect(ok).toBe(false);
      expect(w.find("[data-testid=sign-out]").exists()).toBe(true);
      expect(w.html()).toContain("alice@example.com");
    });

    it.each([
      ["the session was known before", alice],
      ["no session was ever read", null],
    ])("and the backend says it failed: it is not announced as signed in (%s)", async (_name, known) => {
      const { w, ok } = await start(known, alice);
      expect(ok).toBe(false);
      expect(w.get(".bc-signin-status").text()).toContain("did not complete");
      expect(w.get("[data-testid=announcer]").text()).not.toContain("Signed in");
      expect(w.find("[data-testid=sign-out]").exists()).toBe(true);
    });
  });

  it("after an erase whose session read fails the user stays signed in, and another user still gets an empty chat", async () => {
    const { svc } = setup([{ type: "text_delta", text: "Balance of ALICEADDRESS" }], []);
    let now: SessionState | null = alice;
    svc.auth.session = vi.fn(async () => now);
    const w = await chat(svc);
    now = null;
    await sharedCore()!.resetConversation();
    await flushPromises();
    expect(w.findAll(".bc-msg")).toHaveLength(0);
    expect(w.find("[data-testid=sign-out]").exists()).toBe(true);
    await sharedCore()!.chat.send("again");
    await flushPromises();
    expect(w.findAll(".bc-msg")).toHaveLength(2);
    now = user("key-b", "bob@example.com");
    await sharedCore()!.chat.refreshSession();
    await flushPromises();
    expect(w.findAll(".bc-msg")).toHaveLength(0);
  });

  it("a sign-in that really failed is reported as failed and leaves the signed-in user's chat", async () => {
    const { w } = await signInAgain(alice, async () => "Failed" as const);
    expect(w.get(".bc-signin-status").text()).toContain("did not complete");
    expect(w.html()).toContain("ALICEADDRESS");
  });

  it("the same user keeps the conversation, the card and the draft", async () => {
    const { w } = await signInAgain({ ...alice, sessionId: "s-new", email: "alice.new@example.com" });
    expect(w.findAll(".bc-msg")).toHaveLength(2);
    expect(w.findAll("article.bc-card")).toHaveLength(1);
    expect(w.get<HTMLTextAreaElement>("textarea").element.value).toBe("alice's draft");
  });

  it("clears the conversation when it cannot be read who signed in", async () => {
    const { w } = await signInAgain(null);
    expect(w.findAll(".bc-msg")).toHaveLength(0);
  });

  it("remembers whose transcript is on the screen after that user's session expired", async () => {
    const { svc } = setup([{ type: "text_delta", text: "Balance of ALICEADDRESS" }], []);
    let now: SessionState = alice;
    svc.auth.session = vi.fn(async () => now);
    const w = await chat(svc);
    svc.transport.send = vi.fn(async function* (): AsyncGenerator<ChatEvent> {
      now = { sessionId: "s3", tier: "Anonymous", scopes: [], expiresAt: alice.expiresAt };
      throw new TransportError("chat failed: 401", 401, SESSION_EXPIRED);
    });
    await w.get("textarea").setValue("next");
    await w.get("[data-testid=send]").trigger("click");
    await flushPromises();
    expect(w.html()).toContain("ALICEADDRESS"); // the same person usually signs in again
    svc.auth.startLogin = vi.fn(async () => {
      now = user("key-b", "bob@example.com");
      return { authRequestId: "r1", loginUrl: "https://chat.biatec.io/auth/login" };
    });
    await w.get(".bc-signin-card button").trigger("click");
    await vi.waitFor(() => expect(w.html()).toContain("bob@example.com"));
    expect(w.html()).not.toContain("ALICEADDRESS");
  });
});
