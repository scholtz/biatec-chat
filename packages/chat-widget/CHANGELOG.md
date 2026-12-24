# Changelog

All notable changes to `@biatec/chat-widget`. Versions follow [semver](https://semver.org/); before 1.0 a minor
version may change the public API. Releases are tagged `chat-widget-v<version>`.

## Unreleased

- "Signed out" is shown only when the backend has confirmed it. When the check fails, the chat and the Sign out button stay and the widget says that the user may still be signed in.
- When the session cannot be read right after a completed sign-in, the widget tries a few more times before it clears the chat. If an action was under way then, it says that its outcome is not known and where to look.
- An action of which only some steps were done reads "Completed in part", never "Completed".
- A link in a reply always shows its real host, unless its label is exactly that host. Invisible characters that change the direction of text are removed from replies and cards, so they cannot reverse the host, an address or an amount.
- A change of the agent mode sends only the mode, and Pause or Resume only the pause, so a tab with an old state does not undo what was set in another one. If the permissions were changed elsewhere at the same moment, the dialog shows the current state and says so. Raising the mode and Resume need a backend of the same release or newer; Pause and lowering the mode also work with an older one.
- Activity no longer logs "Rejected on phone" for an action that was cancelled in another tab.
- The standalone build is about 5 kB smaller (gzip): the message compiler of `vue-i18n` is left out.
- When a different user signs in, the widget clears the previous user's messages, cards, Activity, conversation list and unsent draft. The same user signing in again keeps them. A sign-in that completes after the widget stopped waiting for it is recognised too.
- The bundled `vue-i18n` is 11.4.29 (was 11.4.16), which fixes GHSA-9qc3-h48f-7h96, GHSA-7356-3q55-jvxm and GHSA-786j-gfwp-vhm5. The widget does not use the affected function (HTML messages with `escapeParameter`), and nothing changes for host pages; the bundles grow by about 3 to 4 kB gzipped.
- While the widget waits for a sign-in, scope elevation or sign-out in the popup, the header shows a Cancel button. The widget no longer treats a closed popup (`popup.closed`) as a cancel, so the identity provider can send `Cross-Origin-Opener-Policy: same-origin` on its pages; a wait ends by the status poll, the timeout or Cancel. Cancel is not reported as a failure: the widget returns to idle with a neutral announcement, and a sign-in or sign-out that completed just before the press is reported as it really ended.
- An action whose outcome is not known (a lost confirm answer, an approval whose result did not arrive) is shown as "Outcome not known" with where to look and a Check again button, never as failed or "nothing was signed". The widget asks the backend what became of it, and does the same for a submitted transaction that is not confirmed yet.
- A step of a multi-step action that is not built yet is shown as "Not prepared yet" and offers no Confirm; the card says what to do next.
- Only the backend says that a phone approval timed out. With a computer clock that runs ahead, the card keeps waiting while the phone can still approve.
- After the agent was paused or the session ended during a phone approval, the card is closed with the reason instead of offering a Confirm that would be refused.

## 0.1.0 (2026-10-20, first npm publish)

- First public release: the Vue 3 plugin `BiatecChat` (ESM and UMD, Vue as a peer dependency), `BiatecChatInline`,
  `BiatecAiChip` and the host API `useBiatecChat()` (`open`, `close`, `ask`, `setPageContext`, `setTheme`,
  `setLocale`).
- New standalone entry `@biatec/chat-widget/standalone` for non-Vue hosts (React, Docusaurus, plain HTML), Vue
  bundled, as an ES module and a one-script-tag IIFE (`window.BiatecChat`): `mountBiatecChat()`, `unmount()`,
  `autoMount()`, `useBiatecChat()`.
- New option `hostDarkAttribute` (for example `data-theme=dark`) for `theme: 'host'` on sites that mark dark mode with
  an attribute instead of a class; the standalone build uses it by default.
- New host CSS variable `--bc-offset-top` (default `0px`): the open floating panel stays below a fixed top navbar on
  short viewports (its height is capped at `100vh - offset-top - offset-bottom - 24px`).
- Published types are self-contained (no dependency on the unpublished `@biatec/chat-protocol`).
- `vue-i18n` and `lucide-vue-next` are bundled and are no longer runtime dependencies; `vue` is an optional peer
  (needed by the Vue plugin, not by the standalone build).
