# Shipyard

Your agent writes the app. Shipyard gets it to TestFlight.

It's a Mac app and a command line tool for people building iPhone and iPad apps with Claude Code, Codex or another agent. Press Ship, or let the agent run `shipyard ship`. Either way you watch the same build in the same window.

![Shipyard showing build 55 of a sample app, ready to ship](docs/shipyard.png)

Each ship runs in a clean copy of your branch, so what you're editing is never touched:

1. **Tests** on a simulator. A test that fails is tried once more.
2. **Archive**, signed for the App Store.
3. **Upload** to App Store Connect.
4. **Processing** and **Beta App Review**, watched until Apple is done.
5. **TestFlight.** The build goes to your testers.

If a step fails, Shipyard says why, and Retry skips what already passed.

## What you need

- A Mac with macOS 15 or later, and Xcode, opened once.
- A paid [Apple Developer](https://developer.apple.com/programs/) account.
- Your app in a git repo, pushed to a remote named `origin`. Shipyard ships what's pushed, not what's on your disk.

## Install

Download [Shipyard.dmg](https://github.com/danromero/shipyard/releases/latest/download/Shipyard.dmg), open it and drag Shipyard to Applications.

Or build it yourself, which also installs the `shipyard` command if you have Homebrew:

```sh
git clone https://github.com/danromero/shipyard && cd shipyard
./install.sh
```

## First build

You do the Apple parts once. They take a browser and can't be scripted.

1. **Create the app at Apple.** In [App Store Connect](https://appstoreconnect.apple.com/apps) → Apps, press + and choose your bundle ID. If it isn't listed, register it under [Identifiers](https://developer.apple.com/account/resources/identifiers/list) first.
2. **Add a tester group.** In the app's TestFlight tab, make an internal group with automatic distribution on, and add yourself. Internal testers don't wait for Apple's review.
3. **Make a key.** In App Store Connect → Users and Access → Integrations → App Store Connect API, generate a **team** key with the **Admin** role. Other roles can't sign. Download the `.p8` file and keep a copy, because Apple offers it once. Note the issuer ID above the list of keys.
4. **Connect the key.** Open Shipyard, press Connect and give it the file and the issuer ID. The key stays on your Mac ([details](SECURITY.md)).
5. **Choose your app's folder.** Shipyard reads the Xcode project and lists only what's left to fix, such as a missing team.
6. **Press Add App.** That writes `release.json` to the repo. Commit and push it, so your agent and other Macs ship the same way.
7. **Try Build → Dry Run.** It tests, archives and signs without uploading, so it finds a wrong key or team early. Then press Ship.

If Apple asks about encryption after the first upload, answer it in TestFlight and press Retry.

## Use it with an agent

Tell your agent:

> Set up Shipyard for this app and do a dry run. Follow https://github.com/danromero/shipyard/blob/main/AGENTS.md

That guide covers install, setup, shipping and fixing failures from the command line. For later sessions, paste this into your repo's `CLAUDE.md` or `AGENTS.md`:

```md
Ship to TestFlight with the `shipyard` command. It ships what's pushed, so commit and push first, and ask me before `shipyard ship .` or `shipyard retry .`. Guide: https://github.com/danromero/shipyard/blob/main/AGENTS.md
```

## How it ships

The sliders button in the toolbar sets these for each app:

| | |
| --- | --- |
| **After it ships** | Push the new build number, open a pull request (needs the [GitHub CLI](https://cli.github.com)), tag the commit, or leave git alone |
| **Tests** | Every build, or skip |
| **Testers** | The TestFlight group |

`release.json` can also run your own commands: `hooks.archiveCheckCommand` before the upload, and `hooks.postLiveCommand` once a build is live.

## Shipping from more than one Mac

Run `shipyard config set . coordinateReleases true`, commit and push `release.json`, then pull on every Mac. Use a version of Shipyard that supports coordination everywhere you ship. The Macs need the same App Store app ID and a shared writable `origin` with one URL for both fetch and push. Older clients and separate forks won't see the lock.

Ship, retry and resume reserve a temporary branch named `shipyard/release-lock/<app-id>`. This requires permission to create and delete that branch even if you skip the build-number push. Exclude these branches from push-triggered CI. Dry runs don't reserve a branch. Different apps can ship in parallel.

For repositories where branch pushes trigger previews, use `shipyard config set . coordinateReleases tag`. This reserves a temporary lightweight tag under `refs/tags/shipyard/release-lock/<app-id>`. Keep this namespace out of tag-triggered CI and separate from published `testflight/*` tags. Check tag creation and deletion permissions first.

Change modes only with all releases idle and both lock namespaces clear. Upgrade every Mac before pushing the manifest, then pull it everywhere. The branch-only coordination client rejects the string `"tag"`. This version also refuses mismatched local and pushed modes. To roll back, follow the same idle checks, restore `true` everywhere, then downgrade.

If another Mac is shipping, Shipyard checks every five seconds for up to 30 minutes. You can cancel while waiting. Once it gets the lock, Shipyard refreshes the release branch and checks Apple again. It retries the reservation only, never an upload.

After waiting, Shipyard skips a duplicate when a published TestFlight tag or build-number commit identifies the same source and Apple confirms that build is live for the selected group. New changes can still ship. With `afterShip: nothing` or `--no-push`, there may be no shared record to prove what shipped, so another build can follow.

**After a crash or failed cleanup**, first confirm the other run has stopped and check App Store Connect for an upload. A timeout never breaks the lock. To remove a stale reservation, replace `123456789` with the app ID and inspect the first command's output. Replace `OBSERVED_SHA` with that exact hash in the second command. For tag mode, replace every `refs/heads/` below with `refs/tags/`. If the ref changed, stop and check again.

```sh
git ls-remote origin refs/heads/shipyard/release-lock/123456789
git push --force-with-lease=refs/heads/shipyard/release-lock/123456789:OBSERVED_SHA origin :refs/heads/shipyard/release-lock/123456789
```

## Left out on purpose

- **App Store releases.** Shipyard stops at TestFlight.
- **A build server.** It uses your Mac and your Xcode.
- **Mac, Watch and TV apps** on their own. iPhone and iPad only, with their extensions.

## Working on it

This is a starting point. Change what you like, or ask your agent to.

```sh
swift test
scripts/screens.sh /tmp/shots    # every screen from sample data, light and dark
```

`Sources/ShipyardCore` is the engine, `Sources/Shipyard` the app, and `Sources/ShipyardCLI` the command line. `release.json` is `AppEntry` in `AppConfig.swift`.

[MIT](LICENSE)
