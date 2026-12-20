# Jamf RecoveryLock Update.sh

![Shell](https://img.shields.io/badge/shell-bash-yellow.svg)
![License](https://img.shields.io/badge/license-MIT-blue.svg)
![Version](https://img.shields.io/badge/version-1.7.0-green.svg)
![Jamf Pro](https://img.shields.io/badge/Jamf%20Pro-11.0+-orange.svg)
![macOS](https://img.shields.io/badge/macOS-13.0+-blue.svg)

Set, view, or clear the Recovery Lock password/passcode on one Apple silicon Mac through the Jamf Pro API.
It runs from Terminal and asks for everything it needs. It does not take the password as an argument and does not run as a Jamf policy.

Author: Ellie Romero

---

## Contents

- [Requirements](#requirements)
- [Quick start](#quick-start)
- [What it does, step by step](#what-it-does-step-by-step)
- [Jamf Pro endpoints and privileges](#jamf-pro-endpoints-and-privileges)
- [How the password is handled](#how-the-password-is-handled)
- [What it cannot tell you](#what-it-cannot-tell-you)
- [Error codes](#error-codes)
- [Test log](#test-log)
- [Known limits](#known-limits)

---

## Requirements

| Item | Needed for |
|---|---|
| macOS with `plutil` and `curl` | Running the script (both ship with macOS) |
| A Terminal session | Prompts are read from `/dev/tty`, so the script stops if there is no terminal |
| Jamf Pro account or API client | Reading the Mac's inventory and sending MDM commands |
| Apple silicon Mac enrolled in Jamf Pro | The target. Recovery Lock applies to Apple silicon only |

### Privileges

Use an API client (recommended) or an account with these Jamf Pro privileges. Names are as listed on the Jamf Pro instance used for testing.

| Privilege | Used for |
|---|---|
| Read Computers | Reading the Mac's inventory (name, serial, management ID) |
| View MDM command information in Jamf Pro API | Polling the command's status |
| Send Set Recovery Lock Command | Set and clear |
| View Recovery Lock | Reading Jamf's stored password (View only) |

Send Verify Recovery Lock Command also exists in Jamf Pro, but the script does not use it.

---

## Quick start

```bash
git clone <repo-url>
cd jamf_recovery_lock
bash jamf_recovery_lock.sh
```

`bash` runs the script directly, so the file does not need the executable bit.

You will be asked for:

1. The Jamf Pro URL. The host is enough, for example `acme.jamfcloud.com`.
2. The auth method: `1` for an API client (recommended), `2` for a username and password.
3. The API client ID and secret, or the username and password. Secrets are typed blind.
4. The computer ID (the number at the end of the Mac's page in Jamf Pro). The script reads the Mac's record and shows its name and serial, then asks you to confirm.
5. The operation: view, set or clear.

When the run finishes, the token is invalidated and the private working directory is removed.

You can set `JAMF_URL` and `JAMF_AUTH_METHOD` in the environment to skip those two prompts.

---

## What it does, step by step

The script is organised as numbered sections. The flow below follows the `MAIN` section and the functions it calls.

```
1  Preflight         plutil, curl, and a terminal present
2  Settings          Jamf URL, auth method, validated
3  Work directory    private temp dir (mode 700), files 600, umask 077
4  Token             POST /api/v1/oauth/token  or  POST /api/v1/auth/token
5  Server check      GET /api/v1/jamf-pro-version
6  Loop
   6a  Read Mac     GET /api/v4/computers-inventory/{id}?section=GENERAL&section=HARDWARE
   6b  Choose op     view | set | clear
   6c  Read password (set only): typed twice, must match
   6d  Confirm       Mac name, serial, operation. Default is No
   6e  Check token   GET /api/v1/jamf-pro-version (a 401 means it expired)
   6f  Send          POST /api/v2/mdm/commands   (SET_RECOVERY_LOCK)
   6g  Poll          GET /api/v2/mdm/commands?filter=uuid==<id>   (up to 10 tries, 6 s apart)
   6h  Check Jamf    GET /api/v4/computers-inventory/{id}/view-recovery-lock-password
   Another command with the same token? [y/N]
7  Exit              invalidate token (POST /api/v1/auth/invalidate-token), remove work dir
```

### Choosing the Mac

You type the computer ID. The script reads that record and shows the name, serial and management ID. Check the serial against the Mac in front of you before you confirm. The serial check is the main guard against setting a password on the wrong Mac.

### Set and clear

Set and clear use the same command: `SET_RECOVERY_LOCK` on `POST /api/v2/mdm/commands`. A clear is a set with an empty `newPassword`. Nothing else differs.

A password made only of spaces is a valid Set. Recovery Lock accepts it, so this is how the lock is turned off in practice. The script does not block it. If the password is spaces only, the error message shows no response body, because the response could repeat the password.

### Polling

Jamf answers HTTP 201 when the command is queued, which only means the server accepted it. The script then polls the command's `commandState` until it is `ACKNOWLEDGED` (the Mac processed it), `FAILED` or `CANCELED`, or until 10 tries are used up.

### Checking Jamf's copy

After a successful set or clear, the script reads Jamf's stored password once and reports what it found. It does not read the Mac itself, so this check is only as current as Jamf's copy (see [What it cannot tell you](#what-it-cannot-tell-you)).

### Token handling

- The token is kept in a private file in the work directory and passed to `curl` with `-H @file`, so it never appears in a process list.
- Credentials are sent to `curl` on standard input (`--config -`), so they never appear in a process list either.
- Before each send, the token is checked. If it expired while you were typing, a new one is requested, and the password you already typed is kept.
- Once the run is over, the token is invalidated (HTTP 204 is the normal answer).

### Prompts and timeouts

Every prompt waits at most 300 seconds (`PROMPT_TIMEOUT`). Ctrl-D at a prompt stops the step cleanly. An unattended run cannot hang on a prompt.

---

## Jamf Pro endpoints and privileges

| Step | Method and path | Privilege | Notes |
|---|---|---|---|
| Token (API client) | `POST /api/v1/oauth/token` | none listed | Form-encoded client credentials |
| Token (account) | `POST /api/v1/auth/token` | none listed | HTTP basic auth |
| Server version | `GET /api/v1/jamf-pro-version` | none listed | Used as a cheap token check too |
| Read the Mac | `GET /api/v4/computers-inventory/{id}?section=GENERAL&section=HARDWARE` | Read Computers | Reads name, serial, management ID |
| Send | `POST /api/v2/mdm/commands` | Send Set Recovery Lock Command | Body: `SET_RECOVERY_LOCK` with `newPassword` |
| Poll | `GET /api/v2/mdm/commands?filter=uuid==<id>` | View MDM command information in Jamf Pro API | Reads `commandState` |
| View / check | `GET /api/v4/computers-inventory/{id}/view-recovery-lock-password` | View Recovery Lock | 404 means no password is stored (see below) |
| Sign out | `POST /api/v1/auth/invalidate-token` | none | Returns 204 |

### What a 404 on the stored password means

The script reads a 404 on the stored-password endpoint as "no password stored". This is an inference from testing. The API reference does not state the meaning of that 404. If Jamf returns a 404 for another reason (for example an endpoint that doesn't exist on an older server), the script would give the wrong answer. A 404 on the inventory endpoint is more likely a server version question. Confirm both on your server before you rely on them.

---

## How the password is handled

- The password is typed blind, twice. Both entries must match.
- It is never printed, logged, or put on a command line.
- Passwords containing a control character are refused, because they cannot be sent.
- It is cleared from memory once the command is sent or the step fails.
- The request and response files are removed after each call. The token file lasts the session and is removed on exit.
- Error responses are printed with the password removed from the text. If the password is spaces only, the body is not printed at all.

If the Mac has a recoveryOS password and you lose it, the Mac cannot be recovered without a reinstall. Record the password somewhere you can find it again before you set it.

---

## What it cannot tell you

- **Jamf's copy can be out of date (PI-1425).** View shows what Jamf holds, not what the Mac holds. A set may not update Jamf's copy, and a clear may not remove it.
- **An acknowledgement is not proof.** `ACKNOWLEDGED` means the Mac processed the command. It does not mean the password is now the one you typed, or that it is gone.
- **The Mac's recovery screen is the test.** After every set and clear, start the Mac in recovery and check whether it asks for a password.
- **Verify is not used.** The script cannot tell whether a password is right without knowing it, so it does not offer Verify Recovery Lock.

---

## Error codes

Every HTTP status the script can meet is mapped to a plain reason (`http_reason`). Examples:

| Code | Reason shown |
|---|---|
| 200 | OK |
| 401 | Token expired or rejected. The script signs in again where it can |
| 403 | Invalid permissions. The account or API client lacks the privilege for this resource |
| 404 | Not found. For the stored password, this means no password is stored |
| 000 | No HTTP response. Check the network, then try again |

The full list, 200 to 503, is in the script's `http_reason` function.

---

## Test log

Tests were run during development against a scripted fake Jamf server, a pseudo-terminal, and a live Jamf Pro instance. Nothing here was run against a production Mac except where stated.

### Fake Jamf server (scripted HTTP responses)

Run on version 1.7.0 on 2026-12-20. Result: all checks passed.

| Check | Result |
|---|---|
| Basic-auth token | Token returned |
| Server version check | Jamf Pro 11.30.2 read |
| API client token, secret with `"` and `\` in it | Token returned. Secret not in the process list |
| Read stored password (Mac with a password) | `STORED=yes` |
| Send SET_RECOVERY_LOCK | Command ID returned |
| Poll the command | `commandState` ACKNOWLEDGED |
| No response from the server | Reported as HTTP 000, with the network hint |
| Token check | Valid (exit 0) |

Earlier, the same harness also covered: the 404 path on the stored password, a clear sent to the v2 command endpoint (HTTP 201), and the HTTP reason mapping.

### Pseudo-terminal (prompts)

Run on version 1.6.5. Not re-run on 1.7.0. Test results:

| Test | Result |
|---|---|
| Ctrl-D at the password prompt | Returned with an error. It did not loop |
| Prompt with no answer, 2-second timeout | Returned with "No answer" and an empty value |
| Typed answer | Returned as typed |
| Password typed twice, with a space | Both entries matched. Accepted |

### Live Jamf Pro (11.34.1)

Run on an earlier version of the script (before the privilege check was removed). Results:

| Check | Result |
|---|---|
| Basic-auth sign-in | Worked |
| Stored password, Mac A (a password is stored) | Shown to the operator |
| Stored password, Mac B (none stored) | HTTP 404, reported as "no password stored" (inference, see above) |
| Token invalidation | HTTP 204 |

Not yet tested live: a v2 clear, the serial field name on a live server (taken from sample JSON), and a set followed by a recovery-screen check.

---

## Known limits

- **Apple silicon only.** Recovery Lock does not apply to Intel Macs.
- **One Mac per run.** Run it again to change another Mac. The token can be reused for more commands within the same run.
- **No Verify.** See above.
- **Inference on 404.** See above.
- **Prompt timeout cancels the step.** A password typed after 300 seconds must be entered again.
- **Interactive only.** It needs a terminal (`/dev/tty`) for its prompts, so it cannot run from a Jamf policy.
