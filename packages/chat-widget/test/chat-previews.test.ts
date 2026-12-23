import { describe, it, expect, afterEach, vi } from "vitest";
import { mount, flushPromises, type VueWrapper } from "@vue/test-utils";
import type { ActionPreview, ActionPreviewStatus, ChatEvent, SessionState } from "@biatec/chat-protocol";
import BiatecChatRoot from "../src/components/BiatecChatRoot.vue";
import { sharedCore, type WidgetServices } from "../src/api/core";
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

  it("a network error on confirm shows a note and nothing is confirmed", async () => {
    const { svc, confirm } = setup([card(preview())], []);
    confirm.mockRejectedValueOnce(new Error("offline"));
    const w = await chat(svc);
    await confirmClick(w);
    expect(w.get(".bc-preview-note").text()).toContain("Nothing was signed");
    expect(sharedCore()!.activity.entries.some((e) => e.title === "confirmed")).toBe(false);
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

  it("maps a bare 401 to sign_in_required and an error body to a failure", async () => {
    const mk = (body: unknown, status: number) =>
      new PreviewClient({ ...base, fetch: (async () => new Response(body === null ? "" : JSON.stringify(body), { status })) as unknown as typeof fetch });
    expect((await mk(null, 401).confirm("p", "h")).status).toBe("sign_in_required");
    const gone = await mk({ error: "Expired", message: "Preview expired." }, 410).confirm("p", "h");
    expect(gone.status).toBe("error:Expired");
    expect(gone.message).toBe("Preview expired.");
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
