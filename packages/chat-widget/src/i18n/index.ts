import { createI18n, type MessageContext } from "vue-i18n";
import ui from "./en/ui.json";
import cards from "./en/cards.json";
import chat from "./en/chat.json";
import agent from "./en/agent.json";
import activity from "./en/activity.json";
import safe from "./en/safe.json";
import data from "./en/data.json";
import skUi from "./sk/ui.json";
import skCards from "./sk/cards.json";
import skChat from "./sk/chat.json";
import skAgent from "./sk/agent.json";
import skActivity from "./sk/activity.json";
import skSafe from "./sk/safe.json";
import skData from "./sk/data.json";
import exportView from "./en/export.json";
import skExportView from "./sk/export.json";

/** One catalog file per feature (ui, shell, chat, cards, agent, data) so parallel UI tasks never edit the same file. */
export const en = { ...ui, ...cards, ...chat, ...agent, ...activity, ...safe, ...data, ...exportView };
/** Slovak catalog with exactly the keys of `en` (a test enforces the parity). */
export const sk = { ...skUi, ...skCards, ...skChat, ...skAgent, ...skActivity, ...skSafe, ...skData, ...skExportView };

/**
 * The one piece of the message syntax the catalogs use: `{name}`. The standalone build leaves the full message compiler of vue-i18n out (about
 * 5 kB of gzip); a test compares every text with that compiler, so any other syntax in a catalog fails there.
 */
export function compileMessage(message: string) {
  const parts = message.split(/\{(\w+)\}/);
  return (ctx: MessageContext): string => parts.map((p, i) => (i % 2 ? String(ctx.named(p) ?? "") : p)).join("");
}

export const i18n = createI18n({
  legacy: false,
  locale: "en",
  fallbackLocale: "en",
  messages: { en, sk },
  messageCompiler: (message) => compileMessage(message as string),
  missingWarn: false,
  fallbackWarn: false,
});

export const t = (key: string, named?: Record<string, unknown>): string =>
  named ? i18n.global.t(key, named) : i18n.global.t(key);

/** Switches the widget language; unknown locales keep falling back to English. */
export function setLocale(locale: string): void {
  i18n.global.locale.value = locale.split("-")[0]! as never;
}

/** The catalog locale that resolves for a requested one: the language itself when it has messages, else English. */
export function resolvedLocale(locale: string): string {
  const base = locale.split("-")[0]!;
  return (i18n.global.availableLocales as string[]).includes(base) ? base : "en";
}
