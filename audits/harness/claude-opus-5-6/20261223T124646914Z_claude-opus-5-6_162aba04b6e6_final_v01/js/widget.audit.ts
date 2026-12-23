// Audit cycle 2: each test asserts the CORRECT behaviour, so it fails while its finding is open. No network: fetch is a local function.
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { defineComponent, h } from "vue";
import { mount } from "@vue/test-utils";
import { useChat } from "@src/components/chat/useChat";
import { ConsentClient } from "@src/components/chat/consent";
import { PreviewClient } from "@src/components/chat/previews";
import { parseBlocks } from "@src/components/chat/format";
import { AuthClient } from "@src/components/chat/auth";

const T0 = Date.parse("2030-01-01T12:00:00Z");
const iso = (ms: number) => new Date(ms).toISOString();
const preview = () => ({ previewId: "p1", capability: "swap", intent: "Send 100 USDC", network: "algorand-testnet", genesisId: "g", status: "AwaitingConfirmation", expectsAuthenticatorApproval: true, expiresAt: iso(Date.now() + 1_800_000), steps: [{ stepId: "s1", index: 0, title: "Send", status: "AwaitingConfirmation", groupHash: "H", assets: [] }] });
const json = (o: unknown, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { "Content-Type": "application/json" } });
const adv = (ms: number) => vi.advanceTimersByTimeAsync(ms);
beforeEach(() => { vi.useFakeTimers({ now: T0, toFake: ["setTimeout", "clearTimeout", "setInterval", "clearInterval", "Date"] }); });
afterEach(() => { vi.useRealTimers(); });

async function chatWith(fetch: any, extra: any = {}) {
  const cfg = { backendUrl: "https://b.test", clientKey: "k", fetch };
  const svc: any = {
    transport: { open: async () => "success", retryOnSignIn: async () => true, send: async function* () { yield { type: "preview_card", preview: preview() }; }, dispose() {} },
    auth: new AuthClient(cfg), previews: new PreviewClient(cfg), consent: new ConsentClient(cfg), cancelPreview: async () => true, ...extra,
  };
  let chat: any;
  mount(defineComponent({ setup: () => ((chat = useChat(svc)), () => h("div")) }));
  await chat.send("x"); await adv(0);
  return { chat, entry: () => chat.messages[1].previews[0] };
}

it("approval_dropped_stream: an approved action whose result was lost is not shown as failed", async () => {
  const consent = (state: string) => ({ previewId: "p1", stepId: "s1", state, bindingCode: state === "Pending" ? "123456" : null, expiresAt: iso(T0 + 300_000) });
  let streams = 0;
  const m = await chatWith(async (u: string) => {
    if (u.endsWith("/confirm")) return json({ status: "consent_pending", message: "", txIds: [], consent: consent("Pending") }, 202);
    if (u.endsWith("/consent/stream")) return new Response(`event: consent_status\ndata: ${JSON.stringify({ type: "consent_status", consent: consent(streams++ ? "Approved" : "Pending") })}\n\n`, { status: 200, headers: { "Content-Type": "text/event-stream" } });
    if (u.endsWith("/consent")) return json({ consent: consent("Approved"), result: null }); // what the backend answers every caller after the one that redeemed the approval
    return json({}, 404);
  });
  await m.chat.confirmPreview("p1"); await adv(330_000);
  expect(m.entry().preview.status).not.toBe("Failed");
});

it("confirm_unknown_outcome: a lost confirm response is not reported as 'nothing was signed'", async () => {
  for (const reply of [() => { throw new TypeError("connection reset"); }, () => new Response("<html>", { status: 504 })]) {
    const m = await chatWith(async (u: string) => (u.endsWith("/confirm") ? reply() : json({}, 404)));
    await m.chat.confirmPreview("p1"); await adv(0);
    expect(m.entry().note).not.toContain("Nothing was signed");
  }
});

it("signout_unreachable: a cancelled sign-out with an unreachable backend is not announced as signed out", async () => {
  let up = true;
  const m = await chatWith(async (u: string) => (!up ? json({}, 503) : u.endsWith("/session") ? json({ sessionId: "s", tier: "Authenticated", email: "a@b", scopes: [], expiresAt: iso(T0 + 9e6) }) : json({}, 404)), { openPopup: () => ({ close() {}, location: { href: "" } }) });
  await m.chat.refreshSession();
  expect(m.chat.tier.value).toBe("Authenticated");
  up = false;
  const p = m.chat.signOut(); await adv(1500); m.chat.cancelSignIn(); await adv(2000);
  expect(await p).toBe(false);
});

it("link_host: a link whose label names another host shows its real host", () => {
  expect(JSON.stringify(parseBlocks("[https://chat.biatec.io](https://tec.io/x)"))).toContain("(tec.io)");
});
