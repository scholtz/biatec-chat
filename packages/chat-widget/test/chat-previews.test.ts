import { describe, it, expect, afterEach, vi } from "vitest";
import { mount, flushPromises, type VueWrapper } from "@vue/test-utils";
import type { ActionPreview, ActionPreviewStatus, ChatEvent, ConsentStatus, SessionState } from "@biatec/chat-protocol";
import BiatecChatRoot from "../src/components/BiatecChatRoot.vue";
import { sharedCore, type WidgetServices } from "../src/api/core";
import type { ConsentApi, ConsentStreamEvent } from "../src/components/chat/consent";
import { PreviewClient, type ConfirmResult, type PreviewApi } from "../src/components/chat/previews";
import { resolveOptions } from "../src/options";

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
    expect(w.get("article.bc-card").attributes("data-status")).toBe("completed");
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
