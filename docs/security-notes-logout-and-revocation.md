# Security notes: logout, sweeper and token revocation

Implements the "Logout" paragraph of `PRODUCT-DESCRIPTION.md`. Code: `backend/Biatec.Chat.Api/Auth/Logout/` and `backend/Biatec.Chat.Api/Sweeper/`.

## What happens when a session ends

Logout (`GET /auth/logout`), the idle sweep, the absolute-lifetime sweep and a new sign-in from a signed-in session (for the session it
replaces) all run the same order, through `ITokenVault.EndAsync`:

1. Read the refresh token (and, for logout, the ID token) from the vault into memory.
2. Revoke the refresh token at Biatec OIDC (RFC 7009, `Oidc:Revocation:Url`). If that is not possible, park the token
   encrypted with the vault's key provider (`Vault:KeyProvider`: `Secret` in stage and production, `Kms` or `Dev`
   elsewhere) in `PendingRevocation`.
3. Delete the vault entry, then the `ChatSession` row.
4. Logout only: clear the `__Host-biatec_session` cookie and redirect to `/connect/endsession` with `id_token_hint`.

The sweeper runs every minute (`Sweeper:Interval`). It skips the idle timeout for a session with an open `ConsentRequest`
(status `Pending`, not yet expired); the absolute lifetime always applies. If the vault cannot be read, or the token can be neither
revoked nor parked, the session is left for the next run so a token is never dropped unrevoked because Redis or the database was
briefly down. Logout does not wait for that: when the token can be neither revoked nor parked, the entry is destroyed, the failure is
logged and the token ages out. A new sign-in in that situation fails and leaves the old session as it was.

A logout that has started is finished even when the browser aborts the request. When the database or the vault cannot be reached, the
browser still loses its cookie (204, no redirect), and the session and its vault entry stay for the sweeper. This also holds when the
tenant itself cannot be read any more (its row is cached for 10 seconds only).

In such an outage only the browser is signed out. The session and its tokens on the server end when the sweeper finds the session due:
after 15 minutes without activity (later while an action is in flight), and in any case at its absolute lifetime of 8 hours. A cookie that was copied before
works until then once the database is back, and using it restarts the 15 minutes.

A refresh token that an administrator's sign-in brings along is revoked or parked right after the code exchange; it is never stored in a vault entry.

## A session that ends during a token refresh

A refresh can be in flight on any replica when a session ends, and it may already have rotated the refresh token (BCHAT-063).

- Ending a session waits up to `Vault:EndWaitTimeout` (5 seconds) for the refresh lock, so the rotated token is normally stored first
  and is the one revoked or parked. A longer refresh does not block it: the session ends without the lock.
- The refresh token is revoked or parked first and the entry then deleted only if it is still the entry that was read; if it changed, the newer token is
  revoked or parked too. A crash in between leaves the entry for the sweeper (at worst the token is parked twice, which is harmless).
- A refresh or an elevation stores its tokens only if the entry still exists and it still holds the lock, so it never re-creates the
  entry of an ended session. Refresh tokens that were issued but not stored are revoked or parked by the replica that got them. The same
  holds for a sign-in or an elevation that is refused or fails after its code was exchanged.
- A refresh, once started, is finished even when the request that needed it is gone.

What remains: a process that dies after Biatec OIDC issued a token and before it is stored or parked loses that token without a record;
it then ages out at Biatec OIDC.

## Known limitation until Biatec OIDC ships revocation

Biatec OIDC has no revocation endpoint yet (row 14 of `required-changes-biatec-oidc.md`). Until `Oidc:Revocation:Url` is
set, nothing is sent: every ended session's refresh token is parked and its vault entry destroyed, and the token **ages out
at Biatec OIDC (30 days today)**. A refresh token stolen from the vault before the session ended stays usable at the IdP
until then. Once the URL is configured, the retry worker (a no-op until then, apart from purging expired rows) revokes the
parked tokens. A parked token is deleted when revocation succeeds or after `Oidc:Revocation:RefreshTokenLifetime` (30 days).
The URL is ignored unless it is on the issuer's origin. Revocation of exactly the presented token (not the whole grant) is
part of row 14; the product depends on it for scope elevation.

## Scope elevation

An elevation (`/auth/elevate`) exchanges a new code for tokens, then replaces the vault entry **under the same Redis lock the refresh
uses** (`ITokenVault.ReplaceAsync`): the entry it replaces is read inside the lock, so a refresh that rotated the tokens meanwhile is
neither overwritten blindly nor left to run against the replaced entry. The refresh token it superseded is then revoked, or parked
in `PendingRevocation` like a logged-out session's, so the sweeper revokes it once a revocation URL is configured. If that last step fails
the elevation still stands (the failure is logged by type).

## ID token in the logout redirect

The spec has the browser follow RP-initiated logout with `id_token_hint`, so the ID token appears once in the `Location`
header of the logout redirect. To keep it out of script reach, logout is a top-level navigation (not a fetch/XHR response),
with `Sec-Fetch-*` checks, `Cache-Control: no-store` and `Referrer-Policy: no-referrer`. The access and refresh tokens never
leave the backend.
