import { computed, reactive, ref, type Ref } from "vue";
import type { AgentMode, AgentSettings, SessionState } from "@biatec/chat-protocol";
import type { ToastMessage } from "../../ui/Toast.vue";
import type { Activity } from "../activity/model";
import { AgentApiError, refusalCode, type AgentApi, type AgentChange, type RefusalCode } from "./api";

/** A change that gives Biatec AI more power: it always goes through the confirm step. */
export type Raise = "prepare" | "resume";
export type DialogStep = "edit" | "confirm" | "revoke";

interface ChatLike {
  session: Ref<SessionState | null>;
  /** See useChat: true to go ahead, false when another user turned out to be signed in, null when that is not known. */
  settled(): Promise<boolean | null>;
  /** Reads the session again; null (and nothing changes) when there is no answer. */
  rereadSession(): Promise<SessionState | null>;
  signOut(): Promise<boolean>;
  send(text: string): Promise<void>;
}

const TOAST_MS = 2800;

/**
 * What the user lets Biatec AI do in this session: reads the mode from the session and changes it through
 * PUT /session/agent. The backend enforces it (T-065); the widget only reflects what the server answered.
 */
export function useAgent(chat: ChatLike, api: AgentApi, activity: Activity, ui: { permissions: boolean }) {
  const signedIn = computed(() => chat.session.value?.tier === "Authenticated");
  const mode = computed<AgentMode>(() =>
    signedIn.value && chat.session.value?.agentMode !== "analyze" ? "prepare" : "analyze",
  );
  const paused = computed(() => signedIn.value && !!chat.session.value?.paused);

  /** Dialog state lives here so the paused banner, the aside and refusals can open it at the confirm step. */
  const dialog = reactive({ step: "edit" as DialogStep, draft: "analyze" as AgentMode, raise: null as Raise | null, ack: false });
  const saving = ref(false);
  /** i18n key of the last failed change, shown in the dialog. */
  const error = ref("");
  const refusal = ref<RefusalCode | null>(null);
  const toasts = reactive<ToastMessage[]>([]);
  let toastId = 1;

  function toast(text: string, tone: ToastMessage["tone"] = "neutral"): void {
    const id = toastId++;
    toasts.push({ id, text, tone });
    setTimeout(() => dismiss(id), TOAST_MS);
  }
  function dismiss(id: string | number): void {
    const i = toasts.findIndex((m) => m.id === id);
    if (i >= 0) toasts.splice(i, 1);
  }

  function open(raise: Raise | null = null): void {
    dialog.draft = raise === "prepare" ? "prepare" : mode.value;
    dialog.raise = raise;
    dialog.ack = false;
    dialog.step = raise ? "confirm" : "edit";
    error.value = "";
    ui.permissions = true;
  }
  /** Confirm or revoke step back to the edit step. */
  function back(): void {
    dialog.step = "edit";
    dialog.raise = null;
    dialog.ack = false;
    error.value = "";
  }
  /** Esc order: a confirm or revoke step goes back first, then the dialog closes. */
  function escape(): void {
    if (dialog.step !== "edit") back();
    else close();
  }
  function close(): void {
    ui.permissions = false;
    dialog.step = "edit";
    dialog.raise = null;
    dialog.ack = false;
  }

  /**
   * A backend from before T-270 (during a rollout, or rolled back) answers 400 to a change of one field. Pausing and lowering are the user's safety
   * controls, so they are then sent with both fields, the other one as the backend has it now. Never for a change that allows more: with both
   * fields it could also undo what another tab restricted.
   */
  async function send(change: AgentChange): Promise<AgentSettings> {
    try {
      return await api.setAgent(change);
    } catch (e) {
      if (!(e instanceof AgentApiError && e.status === 400 && change.paused !== false && change.mode !== "prepare")) throw e;
      const user = chat.session.value?.userKey;
      const now = await chat.rereadSession();
      if (now?.tier !== "Authenticated" || now.userKey !== user) throw e;
      return api.setAgent({ mode: now.agentMode ?? "analyze", paused: now.paused ?? true, ...change });
    }
  }

  /** Sends the change; on success the session (and so the status pill) shows what the server enforces. */
  async function apply(change: AgentChange): Promise<boolean> {
    if (saving.value || !signedIn.value) return false;
    const before = { mode: mode.value, paused: paused.value };
    saving.value = true;
    error.value = "";
    try {
      const mine = await chat.settled();
      if (mine === false) {
        close(); // the change was the previous user's
        return false;
      }
      if (!mine || !signedIn.value) throw new Error("not signed in");
      const r = await send(change);
      const s = chat.session.value;
      if (s) chat.session.value = { ...s, agentMode: r.agentMode, paused: r.paused };
      // Only what was changed here is the user's entry; the answer may also bring what another tab changed.
      if (change.mode && r.agentMode !== before.mode)
        activity.log({ kind: "permission", title: r.agentMode === "analyze" ? "modeLowered" : "modeRaised", by: "you" });
      if (change.paused !== undefined && r.paused !== before.paused) activity.log({ kind: "permission", title: r.paused ? "paused" : "resumed", by: "you" });
      if (!r.paused && refusal.value === "agent_paused") refusal.value = null;
      if (r.agentMode === "prepare" && refusal.value === "agent_analyze_only") refusal.value = null;
      return true;
    } catch (e) {
      // Changed elsewhere meanwhile: show what holds now, and let the user decide again from there.
      if (e instanceof AgentApiError && e.code === "agent_changed" && (await chat.rereadSession())) {
        back();
        dialog.draft = mode.value;
        error.value = "agent.changed";
      } else error.value = "agent.saveFailed";
      return false;
    } finally {
      saving.value = false;
    }
  }

  /** Lowering is instant: no confirm step. */
  const lower = () => apply({ mode: "analyze" });
  const pause = () => apply({ paused: true });

  /** Applies the raise the user confirmed in the confirm step. */
  async function confirmRaise(): Promise<boolean> {
    if (!dialog.ack || !dialog.raise) return false;
    const ok = dialog.raise === "resume" ? await apply({ paused: false }) : await apply({ mode: "prepare" });
    if (ok) {
      toast(dialog.raise === "resume" ? "agent.toastResumed" : "agent.toastRaised");
      close();
    }
    return ok;
  }

  const revoking = ref(false);
  /** Cancels every open preview first, then signs out. A preview the backend would not cancel dies with the session. */
  async function revoke(): Promise<boolean> {
    if (revoking.value) return false;
    revoking.value = true;
    try {
      const open = activity.openPreviews.value;
      const results = await Promise.all(open.map((p) => api.cancelPreview(p.previewId, p.groupHash)));
      open.forEach((p, i) => results[i] && activity.markCancelled(p.previewId));
      close();
      const ok = await chat.signOut();
      // Only when it is so; the sign-out has cleared the Activity of the conversation before.
      if (ok) activity.log({ kind: "permission", title: "revoked", by: "you" });
      toast(ok ? "agent.toastRevoked" : "agent.toastRevokeFailed", ok ? "neutral" : "danger");
      if (ok) refusal.value = null;
      return ok;
    } finally {
      revoking.value = false;
    }
  }

  /** Feed a confirm response or error body here; a typed agent refusal shows a message with the way out. */
  function reportRefusal(body: unknown): RefusalCode | null {
    const code = refusalCode(body);
    if (code) refusal.value = code;
    return code;
  }

  /** "Show my spending limits": asks through the chat, so the `limits.view` capability answers. */
  function showLimits(text: string): void {
    close();
    void chat.send(text);
  }

  return {
    signedIn,
    mode,
    paused,
    dialog,
    saving,
    error,
    refusal,
    revoking,
    toasts,
    toast,
    dismiss,
    open,
    back,
    escape,
    close,
    apply,
    lower,
    pause,
    confirmRaise,
    revoke,
    reportRefusal,
    showLimits,
  };
}

export type Agent = ReturnType<typeof useAgent>;
