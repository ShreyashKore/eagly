# App updates: future work

What [docs/APP_UPDATES.md](../docs/APP_UPDATES.md) does not do yet. The built
updater is described there; this file is the plan for the rest.

## Admin installs (a folder this user may not write)

Today an app in a folder this user can't write falls back to opening the DMG for
a manual update. Escalating instead is not safe with the current design: the
helper is a script in a user-owned temp folder, and a same-user process could
swap it while the password prompt is up and get root.

A silent update there needs a privileged helper with a protected trust boundary:

- a launchd helper registered with `SMAppService`, installed from the signed app
  bundle, so the privileged code is code-signed and cannot be replaced by the
  user;
- Developer ID signing (and notarization) for the app and the helper, with the
  Team ID check enforced by the helper;
- the helper validates the new bundle and performs the same staged,
  rollback-protected swap.

## Also not built

- Developer ID signing / notarization (would enable the Team ID check for real).
- EdDSA-signed appcast (Sparkle-style). The GitHub digest over HTTPS covers
  corruption; it does not protect against a compromised GitHub account.
- Delta updates, background auto-install without the user pressing Restart.
