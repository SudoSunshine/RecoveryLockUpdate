# jamf_recovery_lock.sh

A Terminal script that sets, views, or clears the Recovery Lock password on one Apple silicon Mac, using the Jamf Pro API.

## What it does

1. **Set a new Recovery Lock password.** Sends `SET_RECOVERY_LOCK` with the new password. The password is typed blind and is not stored.
2. **View the password Jamf holds** for the Mac. This is Jamf's stored copy, not a reading from the Mac, and it can be out of date.
3. **Clear the Recovery Lock password.** Sends `SET_RECOVERY_LOCK` with an empty password.

## Requirements

- macOS, with Terminal. Run it from Terminal, not as a Jamf policy.
- Jamf Pro with an API client (recommended) or an account with the privileges below.
- Apple silicon Mac, enrolled in Jamf Pro.

## Privileges

Create an API role with these four privileges and assign it to the API client. Names are as listed on the Jamf Pro instance used for testing.

| Privilege | Used for |
|---|---|
| Read Computers | Reading the Mac's inventory record (all options) |
| View MDM command information in Jamf Pro API | Checking that a command was acknowledged (all options) |
| Send Set Recovery Lock Command | Set and clear |
| View Recovery Lock | View |

A role with only the first three should work for set and clear. View then returns a 403 with a clear message. The minimum for set and clear is not yet tested on a role of its own.

## Usage

```bash
chmod +x jamf_recovery_lock.sh
./jamf_recovery_lock.sh
```

Or run `bash jamf_recovery_lock.sh` if the file isn't executable. Answer the prompts:

- Jamf Pro URL (the host is enough)
- Authentication: API client (recommended) or username and password
- Computer ID (the number at the end of the Mac's page in Jamf Pro)
- What to do: set, view, or clear

To skip prompts, set `JAMF_URL`, `JAMF_AUTH_METHOD`, and `JAMF_CLIENT_ID` (or `JAMF_USER`) in the environment. The secret or password is always asked for, so it never appears on the command line.

Run `./jamf_recovery_lock.sh --version` to check the version.

## Important

- **A Mac with a recoveryOS password cannot be reached in recovery without it.** Record a new password before you set it.
- **Apple requires the current password to change or remove one.** This script can't send it, so the Mac may refuse a set or clear. A refusal leaves the existing password in place.
- **An acknowledgement means the Mac processed the command**, not that the password is now what you typed. Check the recovery screen to confirm.
- **Jamf's stored copy may not update after a clear** (PI-1425). The Mac's recovery screen is the real test.

## Security

- Passwords are typed blind, never printed or logged, and never passed on the command line.
- Requests and responses pass through a private working directory (mode 700). That directory is removed on exit, and the API token is invalidated.
- The client secret is passed to curl on stdin, not as an argument.

## Tested

- Set, view, and clear, with API client authentication, on one Apple silicon Mac and one Jamf Pro instance (11.34.1). The recovery screen was checked after set and after clear.
- A token that expired mid-session was detected, and the script asked for the secret again.

## Not yet tested

- Username and password authentication.
- The stored-password endpoint for a Mac with no lock. A 404 is reported as "not confirmed" until this is checked.
- Setting a password over an existing one. The refusal message hasn't been captured.
- The prompt timeout, and temporary files after Ctrl-C.
- Older Jamf Pro versions. The inventory and stored-password endpoints are listed in the 11.30.2 API reference.

## License

MIT. See [LICENSE](LICENSE).
