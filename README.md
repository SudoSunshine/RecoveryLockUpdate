# jamf_recovery_lock.sh

A small Terminal script to set, view, or clear the Recovery Lock password on one Mac, using Jamf Pro.

## What it does

- **Set** a new Recovery Lock password.
- **View** the password Jamf has stored for the Mac.
- **Clear** the password.

The script never prints or logs the password you type, and it doesn't keep it after the command is sent.

## What you need

- Jamf Pro, with an API client (or an account)
- An Apple silicon Mac enrolled in Jamf Pro
- The Mac's computer ID (the number at the end of its page in Jamf Pro)

Give the API client these privileges:

| Privilege | Needed for |
|---|---|
| Read Computers | All options |
| View MDM command information in Jamf Pro API | All options |
| Send Set Recovery Lock Command | Set and clear |
| View Recovery Lock | View |

## How to run it

```bash
./jamf_recovery_lock.sh
```

If you get "permission denied", run `bash jamf_recovery_lock.sh` instead. Answer the prompts. To see the version, run `./jamf_recovery_lock.sh --version`.

## Good to know

- If the Mac already has a recoveryOS password, Apple needs the current one to change or remove it. The script can't send it, so the Mac may refuse. If it does, the old password stays in place.
- After a set or clear, check the Mac's recovery screen. That's the real test.
- Jamf's stored copy can be out of date after a clear (PI-1425), so View may still show the old password.
- If View can't confirm a password, the script says so. That doesn't always mean nothing is stored.

## License

MIT. See [LICENSE](LICENSE).
