# Security

Report a problem privately through GitHub: the repo's Security tab, then Report a vulnerability. Please don't open a public issue for it.

## What Shipyard holds

- **App Store Connect keys.** Copied to `~/.appstoreconnect/shipyard`, readable only by you. They are files, not Keychain items, because `xcodebuild` reads a file, and so that a build can finish while the screen is locked. Anything running as you can read them. Remove one in Settings → Accounts, and revoke it at App Store Connect if a Mac is lost.
- **Your repos.** `release.json` holds the app's Apple ID, issuer ID and tester group. It holds no secrets and is meant to be committed.
- **Commands from `release.json`.** Test commands and hooks run as you. Read a repo's `release.json` before you add it, as you would a Makefile.

## What it talks to

Apple, your repo's git remote, and GitHub once a day to ask for the latest version number (Settings → General turns that off). There are no analytics.
