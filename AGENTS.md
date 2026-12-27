# Shipyard, for agents

Shipyard sends an iPhone or iPad app from this Mac to TestFlight. Everything here works from the `shipyard` command. The window shows the same runs.

- **Setting it up or shipping an app:** start at [Install](#install).
- **Changing Shipyard itself:** go to [Working on Shipyard](#working-on-shipyard).

## Rules

- **Ask the person before `shipyard ship`, `retry` or `resume`.** They upload to Apple and can reach testers, and an upload can't be taken back. `repo check`, `doctor`, `dry-run`, `status` and `logs` upload nothing.
- **Never print, read out or commit a `.p8` key.** Pass its path. `release.json` holds no secrets and belongs in git.
- **Only what's pushed ships.** Shipyard builds a clean copy of `origin/<release branch>`, usually `main`. Local edits are ignored without a warning, `release.json` included.
- **Pull after a build goes live.** By default Shipyard commits the new build number and pushes it to the release branch.
- **One run per repo.** A second one stops with "already active".

## Install

```sh
xcodebuild -version        # needs Xcode, opened once
shipyard --help            # already installed?
```

If not, download the app and link its command. Use `/usr/local/bin` where there is no Homebrew folder.

```sh
curl -fL -o /tmp/Shipyard.dmg https://github.com/danromero/shipyard/releases/latest/download/Shipyard.dmg
hdiutil attach /tmp/Shipyard.dmg -nobrowse -mountpoint /tmp/shipyard-dmg
ditto /tmp/shipyard-dmg/Shipyard.app /Applications/Shipyard.app
hdiutil detach /tmp/shipyard-dmg
ln -s /Applications/Shipyard.app/Contents/MacOS/shipyard-cli /opt/homebrew/bin/shipyard
```

Or build from source: clone this repo and run `./install.sh`.

## What the person has to do

These need their Apple Account in a browser. Give them the links and wait.

1. **App record.** [App Store Connect → Apps](https://appstoreconnect.apple.com/apps) → + → New App, with the app's bundle ID. If it isn't listed, they register it under [Identifiers](https://developer.apple.com/account/resources/identifiers/list) first.
2. **Tester group.** In the app's TestFlight tab, an internal group with themselves in it and automatic distribution on. Internal testers skip Beta App Review.
3. **Key.** [Users and Access → Integrations](https://appstoreconnect.apple.com/access/integrations/api) → App Store Connect API → **Team Keys**, role **Admin**. Other roles can't sign. Apple offers the `.p8` download once. Ask for its path and for the issuer ID shown above the keys. Leave the name Apple gave the file.

## Set up an app

```sh
shipyard account add ~/Downloads/AuthKey_XXXXXXXXXX.p8 --issuer <issuer-id> --name <team>
cd <the app's repo>
shipyard repo check .
```

`account add` checks the key with Apple, but not its role. A dry run does that. `repo check` changes nothing and marks what's left with ✗:

| ✗ | Fix |
| --- | --- |
| **Git remote** | Commit, add a remote named `origin` and push |
| **Project** | The Xcode project isn't on the release branch. Commit and push it |
| **Team** | Set `DEVELOPMENT_TEAM` on the app target and its extensions. Ask the person for the team ID |
| **Build number** | Set `CURRENT_PROJECT_VERSION` to a whole number |
| **Apple key** | `shipyard account add`, above |
| **App record** | The person makes the app record or the tester group |

If it read the wrong scheme, name one with `--scheme`. When nothing is left:

```sh
shipyard repo add . [--scheme <scheme>] [--group <tester group>]   # writes release.json
git add release.json && git commit -m "Add release.json for Shipyard" && git push
shipyard doctor .     # checks the settings, git and App Store Connect
shipyard dry-run .    # tests, archives and signs; uploads nothing
```

If the repo already has a `release.json`, `repo add .` only adds it to this Mac.

## Ship

```sh
git push
shipyard ship .
```

The steps are tests (skipped if there are none to run), archive, upload, Apple's processing, review for external groups, then live. The command prints each one and ends when the build is live, which can take minutes or hours, so run it in the background. It exits 0 when the build is live, 1 when a step fails and 143 when cancelled.

From another shell:

```sh
shipyard status . --json   # phase: ready, testing, archiving, uploading, processing, review, live or failed
shipyard logs .            # the newest run, step by step
shipyard logs . --json     # the same for a program: status, failedStep, error, logPath
shipyard cancel .          # stops a run started from the command line
```

Once a run has ended, `status` describes the next build. To see whether a build made it, read `status` in `logs --json`: `succeeded`, `failed` or `cancelled`. For an internal group, "live" means Apple finished processing the build. Ask the person to install it from TestFlight the first time.

## When a step fails

The error comes last, followed by numbered steps when Shipyard recognizes it. `shipyard logs . --full` has all of Xcode's output; search it for `error:`.

1. Fix the cause in the repo, commit and push. That includes changes to `release.json`.
2. After a dry run, run `shipyard dry-run .` again. After a ship, ask, then run `shipyard retry .`. It skips tests, an archive or an upload that still count.

| Error | Fix |
| --- | --- |
| **A test failed** | Run that test in Xcode or with `xcodebuild test`, fix it and push |
| **The project has tests, but the scheme runs none of them** | Add them in Xcode under Product → Scheme → Edit Scheme → Test, share the scheme and push it. Or ask to turn tests off: `shipyard config set . runTests false` |
| **No tests in the scheme. `<folder>` has some** | Not a failure: it shipped without testing that local Swift package. To run its tests, use either fix in the next row |
| **There are no test bundles available to test** | The scheme lists tests Xcode can't find, usually in a local Swift package. If they run on a Mac: `shipyard config set . testCommand "swift test --package-path <folder>"`. If not, add the package's folder to the Xcode project |
| **Cloud signing permission error** | The key isn't Admin. The person makes a new one; then `shipyard account remove <old key ID>` and `account add` |
| **Provisioning profile or App Group** | The App ID lacks a capability the app uses. The person turns it on under Identifiers |
| **Apple refused this key** | Wrong issuer ID, a revoked key, or an agreement waiting in App Store Connect |
| **MISSING_EXPORT_COMPLIANCE** | The person answers the encryption question in TestFlight, then retry. To stop it, set `ITSAppUsesNonExemptEncryption` in the Info.plist. The answer is theirs to give |
| **Build number in use** | Apple already has that number. Check TestFlight before uploading again |
| **Still processing after hours, or the command was closed** | The build is with Apple. `shipyard retry .` goes back to waiting |

## Settings

They live in `release.json`. Change one with `shipyard config set . <key> <value>`, then commit and push. `shipyard config get .` prints them all.

| Key | What it does |
| --- | --- |
| `branch` | The release branch |
| `scheme`, `simulatorName` | What is built, and where tests run |
| `runTests` | `false` skips tests |
| `testCommand` | Your own test command in place of Xcode's |
| `asc.betaGroup` | The TestFlight group |
| `asc.whatToTest` | The What to Test text sent with every build |
| `afterShip` | `push` (default) the build number, open a `pullRequest`, `tag` the commit, or `nothing` |
| `hooks.archiveCheckCommand` | Runs before the upload; a nonzero exit stops the run. Gets `SHIPYARD_ARCHIVE_PATH` and `SHIPYARD_BUILD_NUMBER` |
| `hooks.postLiveCommand` | Runs once the build is live |

Git-ignored `*.local.xcconfig` files are copied into the clean copy, so a signing team can stay out of git. Other ignored files aren't there. A project git ignores is made again with XcodeGen from `project.yml`.

## Where things are

- `~/.config/shipyard/` — the apps and accounts on this Mac
- `~/.appstoreconnect/shipyard/` — keys, readable only by this user
- `~/.local/state/shipyard/runs/` — the last 50 runs, each with `run.json` and `full.log`
- `.shipyard/` in the app's repo — the clean copy and build files. `shipyard prune .` frees the space

## Working on Shipyard

Swift 6, macOS 15 or later, no outside packages.

- `Sources/ShipyardCore/` — the engine. `ReleaseEngine` runs the steps, `AppSetup` and `ProjectReader` read an Xcode project, `AppConfig` is `release.json`, `GitQueue` is git, `AppStoreConnectClient` is Apple's API, `RunStore` is run records and the lock, and `BuildFailure` turns errors into steps.
- `Sources/ShipyardCLI/main.swift` — the command line.
- `Sources/Shipyard/` — the SwiftUI app. Sizes and colors are in `Style.swift`.

```sh
swift build && swift test
scripts/screens.sh /tmp/shots ready failed   # pictures of screens, from sample data
./install.sh                                 # replaces /Applications/Shipyard.app; quit it first
```

Tests don't contact Apple. Teach Shipyard a new failure in `BuildFailure.interpret`, with a test in `BuildFailureTests`.
