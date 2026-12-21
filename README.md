# Jamf Recovery Lock

![Version](https://img.shields.io/badge/version-1.7.0-green.svg)
![License](https://img.shields.io/badge/license-MIT-blue.svg)
![Shell](https://img.shields.io/badge/shell-bash-yellow.svg)
![Jamf Pro](https://img.shields.io/badge/Jamf%20Pro-10.32+-orange.svg)

Set, view or clear the Recovery Lock password on one Apple silicon Mac through the Jamf Pro API.
Run it in Terminal and answer the prompts. It is not a Jamf policy.

Author: Ellie Romero

## Requirements

- macOS (`plutil` and `curl`, both included)
- A Terminal session (prompts read from `/dev/tty`)
- A Jamf Pro API client (recommended) or account with:
  - **Read Computers**
  - **View MDM command information in Jamf Pro API**
  - **Send Set Recovery Lock Command** (set and clear)
  - **View Recovery Lock** (view only)

## Usage

```bash
bash jamf_recovery_lock.sh
```

You are asked for the Jamf Pro host, the auth method, the credentials, the computer ID, and the operation (view, set or clear). Check the serial shown before you confirm. Set `JAMF_URL` and `JAMF_AUTH_METHOD` in the environment to skip the first two prompts.

## How it works

1. Sign in (`/api/v1/oauth/token` or `/api/v1/auth/token`) and check the server (`/api/v1/jamf-pro-version`).
2. Read the Mac's record (`/api/v4/computers-inventory/{id}`).
3. Set and clear send `SET_RECOVERY_LOCK` to `/api/v2/mdm/commands`. A clear is a set with an empty password.
4. Poll the command (`/api/v2/mdm/commands?filter=uuid==…`) until it is acknowledged, failed or cancelled.
5. Read Jamf's stored password (`/api/v4/computers-inventory/{id}/view-recovery-lock-password`) to report what Jamf holds.
6. Invalidate the token on exit (`/api/v1/auth/invalidate-token`).

Every prompt times out after 300 seconds.

## Safety

- The password is typed blind, twice, and must match. It is never printed, logged or put on a command line.
- Credentials and tokens are passed to `curl` through files or stdin, not arguments.
- Working files live in a private directory (mode 700) and are removed on exit.
- A password of spaces only is a valid Set, and it is how the lock is turned off in practice. The script allows it.

## Limits

- **Jamf's copy can be stale (PI-1425).** A set or clear may not update what Jamf stores. Check the Mac's recovery screen after every change.
- **Acknowledged means processed,** not "the password is now what you typed."
- **No Verify.** Without the current password, the script cannot check it.
- **404 on the stored password** is read as "no password stored." This is an inference from testing; the API reference does not say so. Confirm it on your server.
- **Apple silicon only.** Interactive only: it cannot run from a Jamf policy.

## Tests

Run on version 1.7.0 against a scripted fake Jamf server on 2026-12-20. All checks passed:

- Basic and API-client token requests (client secret kept out of the process list)
- Server version read, stored-password read, command send (command ID returned), poll (ACKNOWLEDGED)
- No response from the server is reported as HTTP 000

Earlier tests:

- **Prompts (version 1.6.5, pseudo-terminal):** Ctrl-D at the password prompt returns instead of looping. A 2-second timeout returns with an empty answer. A password typed twice with a space matches and is accepted.
- **Live Jamf Pro 11.34.1 (earlier version):** basic sign-in, stored-password view (one Mac with a password, one with a 404), and token invalidation (204).

Not yet tested live: a clear, the serial field on a live server, and a recovery-screen check after a set.
