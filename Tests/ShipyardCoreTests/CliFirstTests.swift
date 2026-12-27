import Foundation
import Testing
@testable import ShipyardCore

@Suite("CLI-First Core")
struct CliFirstTests {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shipyard-clifirst-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sampleEntry(repoPath: String, name: String = "Demo") -> AppEntry {
        AppEntry(
            name: name,
            repoPath: repoPath,
            branch: "main",
            project: "App.xcodeproj",
            scheme: "App",
            xcconfig: "Config.xcconfig",
            exportOptions: "ExportOptions.plist",
            simulatorName: "iPhone 17 Pro",
            appPaths: ["iPhone"],
            asc: ASCConfig(appId: "123", issuerId: "issuer-1", betaGroup: "Friends")
        )
    }

    @Test("AppConfigEditor get, set, unset, and validation")
    func configEditorRoundTrip() throws {
        var entry = sampleEntry(repoPath: "/tmp/demo")
        #expect(try AppConfigEditor.get(entry, key: "asc.betaGroup") == .string("Friends"))
        #expect(try AppConfigEditor.get(entry, key: "hooks.draftCommand") == .optionalString(nil))

        try AppConfigEditor.set(&entry, key: "asc.betaGroup", value: "Internal")
        try AppConfigEditor.set(&entry, key: "hooks.draftCommand", value: "echo hi")
        try AppConfigEditor.set(&entry, key: "appPaths", value: "iPhone, Shared")
        #expect(entry.asc.betaGroup == "Internal")
        #expect(entry.hooks?.draftCommand == "echo hi")
        #expect(entry.appPaths == ["iPhone", "Shared"])

        try AppConfigEditor.set(&entry, key: "appPaths", value: #"["Core","UI"]"#)
        #expect(entry.appPaths == ["Core", "UI"])

        try AppConfigEditor.set(&entry, key: "hooks.draftCommand", value: nil, unset: true)
        #expect(entry.hooks == nil)

        try AppConfigEditor.set(&entry, key: "hooks.archiveCheckCommand", value: "scripts/check_archive.sh")
        #expect(try AppConfigEditor.get(entry, key: "hooks.archiveCheckCommand") == .optionalString("scripts/check_archive.sh"))
        // Another hook's change keeps it, and so does a round trip through release.json.
        try AppConfigEditor.set(&entry, key: "hooks.draftCommand", value: "echo hi")
        try AppConfigEditor.set(&entry, key: "hooks.draftCommand", value: nil, unset: true)
        #expect(entry.hooks == HooksConfig(archiveCheckCommand: "scripts/check_archive.sh"))
        #expect(try JSONDecoder().decode(AppEntry.self, from: JSONEncoder().encode(entry)) == entry)
        try AppConfigEditor.set(&entry, key: "hooks.archiveCheckCommand", value: nil, unset: true)
        #expect(entry.hooks == nil)

        #expect(throws: Error.self) {
            try AppConfigEditor.set(&entry, key: "branch", value: nil, unset: true)
        }
        #expect(throws: Error.self) {
            try AppConfigEditor.get(entry, key: "not.a.key")
        }
    }

    @Test("AppConfigLoader addRepo, removeRepo, and saveEntry for release.json and inlineApps")
    func configLoaderMutations() throws {
        let root = try makeTempDir("config")
        defer { try? FileManager.default.removeItem(at: root) }

        let repoDir = root.appendingPathComponent("repoA", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        var repoEntry = sampleEntry(repoPath: ".", name: "RepoA")
        let enc = JSONEncoder()
        try enc.encode(repoEntry).write(to: repoDir.appendingPathComponent("release.json"))

        let appsFile = root.appendingPathComponent("apps.json")
        try AppConfigLoader.addRepo(path: repoDir.path + "/", to: appsFile)
        #expect(AppConfigLoader.loadAll(from: appsFile).map(\.name) == ["RepoA"])

        // saveEntry preserves "." in release.json
        repoEntry.repoPath = repoDir.path
        repoEntry.branch = "release"
        try AppConfigLoader.saveEntry(repoEntry, appsFile: appsFile)
        let savedRaw = try JSONDecoder().decode(AppEntry.self, from: Data(contentsOf: repoDir.appendingPathComponent("release.json")))
        #expect(savedRaw.branch == "release")
        #expect(savedRaw.repoPath == ".")

        // removeRepo matches by name
        let removed = try AppConfigLoader.removeRepo(target: "repoa", from: appsFile)
        #expect(removed)
        #expect(AppConfigLoader.loadAll(from: appsFile).isEmpty)

        // inline-only app saveEntry updates apps.json without creating release.json
        let inlineDir = root.appendingPathComponent("inlineB", isDirectory: true)
        try FileManager.default.createDirectory(at: inlineDir, withIntermediateDirectories: true)
        var inlineEntry = sampleEntry(repoPath: inlineDir.path, name: "InlineB")
        let store = ShipyardStore(repos: [], inlineApps: [inlineEntry])
        try enc.encode(store).write(to: appsFile)
        inlineEntry.scheme = "InlineScheme"
        try AppConfigLoader.saveEntry(inlineEntry, appsFile: appsFile)
        #expect(!FileManager.default.fileExists(atPath: inlineDir.appendingPathComponent("release.json").path))
        #expect(AppConfigLoader.loadAll(from: appsFile).first?.scheme == "InlineScheme")
    }

    @Test("DraftStore save, load, and signature resolution")
    func draftStoreRoundTrip() throws {
        let repo = try makeTempDir("draft")
        defer { try? FileManager.default.removeItem(at: repo) }

        let entry = sampleEntry(repoPath: repo.path)
        let c1 = QueuedChange(id: "abc", kind: .new, title: "Added search", included: true)
        let snap = QueueSnapshot(lastBuild: 10, nextBuild: 11, version: "1.0", commit: "deadbeef", changes: [c1], internalCommits: 0, suggestedTheme: "Search support")

        var draft = DraftStore.resolvedDraft(for: entry, snapshot: snap)
        #expect(draft.themeText == "Search support")
        draft.themeText = "Custom theme"
        draft.bullets[0].included = false
        draft.includePerfRollup = true
        try DraftStore.save(draft, repoPath: repo.path)

        let reloaded = DraftStore.resolvedDraft(for: entry, snapshot: snap)
        #expect(reloaded.themeText == "Custom theme")
        #expect(reloaded.bullets[0].included == false)
        #expect(DraftStore.selectedBullets(from: reloaded) == ["Performance improvements and bug fixes"])
    }

    @Test("RepoLock holder parsing and RunRecord live telemetry backwards compatibility")
    func lockAndLiveTelemetry() throws {
        let root = try makeTempDir("lock")
        defer { try? FileManager.default.removeItem(at: root) }

        let parsed = LockHolder.parse("pid=4242 source=cli runId=20261206-demo-ship-abc123 started=2026-12-06T12:00:00Z")
        #expect(parsed.pid == 4242)
        #expect(parsed.source == "cli")
        #expect(parsed.runId == "20261206-demo-ship-abc123")
        #expect(parsed.started != nil)

        let lock = try RepoLock.acquire(repoPath: root.path, source: "cli")
        lock.setRunId("run-123")
        let active = try RunStore.startRun(appName: "Demo", repoPath: root.path, mode: .ship, source: "cli", base: root)
        active.setPlanning(true)
        active.updateLive(phase: .testing, status: "Running tests (12 completed)…", percent: 20, testsRun: 12)
        active.notePlan(ReleasePlan(buildNumber: 77, version: "1.2", skipped: [.tests]))
        active.finish(status: .succeeded)

        let loaded = RunStore.load(id: active.record.id, base: root)
        #expect(loaded?.buildNumber == 77)
        #expect(loaded?.isPlanning == false)
        #expect(loaded?.skippedSteps == [.tests])
        #expect(loaded?.livePhase == "live")
        #expect(loaded?.liveTestsRun == 12)
        lock.release()
    }

    @Test("RepoLock.cancelHolder refuses a run the Shipyard window holds instead of signalling the app")
    func cancelRefusesWindowRun() async throws {
        let root = try makeTempDir("gui-lock")
        defer { try? FileManager.default.removeItem(at: root) }

        // The holder pid is this test process, so a missing guard would SIGTERM the test runner.
        let lock = try RepoLock.acquire(repoPath: root.path, source: "gui")
        defer { lock.release() }
        do {
            try await RepoLock.cancelHolder(repoPath: root.path, timeoutSeconds: 0.2)
            Issue.record("cancelHolder should refuse a run held by the Shipyard window")
        } catch let error as RepoLock.LockError {
            guard case .ownedByWindow = error else {
                Issue.record("Unexpected lock error: \(error)")
                return
            }
        }
        #expect(RepoLock.isHeld(repoPath: root.path))
    }

    @Test("ReleaseEngine copies local xcconfigs and resolves TEAM_ID in ExportOptions")
    func localXCConfigAndTeamIDSubstitution() throws {
        let root = try makeTempDir("teamid")
        defer { try? FileManager.default.removeItem(at: root) }

        let repo = root.appendingPathComponent("repo", isDirectory: true)
        let wt = root.appendingPathComponent("wt", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("apple"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wt.appendingPathComponent("apple"), withIntermediateDirectories: true)

        try "DEVELOPMENT_TEAM = ABCDE12345\n".write(
            to: repo.appendingPathComponent("apple/Signing.local.xcconfig"),
            atomically: true,
            encoding: .utf8
        )
        let copied = ReleaseEngine.copyLocalXCConfigs(fromRepo: repo.path, toWorktree: wt.path, xcconfigRel: "apple/App.xcconfig")
        #expect(copied == ["apple/Signing.local.xcconfig"])

        let team = ReleaseEngine.resolveDevelopmentTeam(worktree: wt.path, xcconfigRel: "apple/App.xcconfig", projectRel: "apple/App.xcodeproj")
        #expect(team == "ABCDE12345")

        let origPlist = wt.appendingPathComponent("ExportOptions.plist")
        try """
        <plist><dict>
        <key>destination</key><string>upload</string>
        <key>teamID</key><string>TEAM_ID</string>
        </dict></plist>
        """.write(to: origPlist, atomically: true, encoding: .utf8)

        let resolvedPath = try ReleaseEngine.prepareExportOptionsPlist(origPath: origPlist.path, worktree: wt.path, teamID: team, dryRun: true)
        let resolved = try String(contentsOfFile: resolvedPath, encoding: .utf8)
        #expect(resolved.contains("<string>ABCDE12345</string>"))
        #expect(resolved.contains("<string>export</string>"))
        #expect(!resolved.contains("TEAM_ID"))
    }

    @Test("RunAudit detects failures, crashed runs, and flaky tests")
    func runAuditDetectsIssues() throws {
        let root = try makeTempDir("audit")
        defer { try? FileManager.default.removeItem(at: root) }

        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        // 1. A failed run
        let failedRun = try RunStore.startRun(appName: "AuditApp", repoPath: repo.path, mode: .ship, source: "cli", buildNumber: 12, base: root)
        failedRun.beginStep(.archive)
        failedRun.failStep(.archive, error: "Provisioning profile missing")

        // 2. A crashed run (status .running, no lock held)
        let stuckRun = try RunStore.startRun(appName: "AuditApp", repoPath: repo.path, mode: .ship, source: "cli", buildNumber: 13, base: root)
        stuckRun.beginStep(.tests)

        // 3. A succeeded run whose log had a flaky test that passed on retry
        let flakyRun = try RunStore.startRun(appName: "AuditApp", repoPath: repo.path, mode: .dryRun, source: "cli", buildNumber: 14, base: root)
        flakyRun.beginStep(.tests)
        flakyRun.log("Test Case '-[AppTests testFlakyTiming]' failed (0.123 seconds).")
        flakyRun.completeStep(.tests, detail: "10 test cases")
        flakyRun.finish(status: .succeeded)

        let report = RunAudit.analyze(appName: "AuditApp", limit: 10, apps: [], base: root)
        #expect(report.runsAnalyzed == 3)
        #expect(report.failed == 1)
        #expect(report.activeOrStuck == 1)
        #expect(report.findings.contains { $0.category == "failure" && $0.severity == .high })
        #expect(report.findings.contains { $0.category == "crash" && $0.severity == .high })
        #expect(report.findings.contains { $0.category == "flaky-tests" && ($0.detail?.contains("testFlakyTiming") ?? false) })
    }

    @Test("RunAudit suppresses resolved failures unless includeResolved is true")
    func runAuditSuppressesResolvedFailures() throws {
        let root = try makeTempDir("audit-resolved")
        defer { try? FileManager.default.removeItem(at: root) }

        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        // Older failed doctor and failed ship
        let failedDoctor = try RunStore.startRun(appName: "Atlas", repoPath: repo.path, mode: .doctor, source: "cli", buildNumber: 5, base: root)
        failedDoctor.beginStep(.preflight)
        failedDoctor.failStep(.preflight, error: "Bad group")

        let failedShip = try RunStore.startRun(appName: "Atlas", repoPath: repo.path, mode: .ship, source: "gui", buildNumber: 5, base: root)
        failedShip.beginStep(.tests)
        failedShip.failStep(.tests, error: "No test bundles")

        // RunStore IDs have 1-second timestamp granularity; cross a second boundary so okShip sorts newer.
        Thread.sleep(forTimeInterval: 1.05)
        let okShip = try RunStore.startRun(appName: "Atlas", repoPath: repo.path, mode: .ship, source: "gui", buildNumber: 6, base: root)
        okShip.beginStep(.tests)
        okShip.completeStep(.tests, detail: "10 test cases")
        okShip.finish(status: .succeeded)

        let defaultReport = RunAudit.analyze(appName: "Atlas", limit: 10, includeResolved: false, apps: [], base: root)
        #expect(!defaultReport.findings.contains { $0.category == "failure" || $0.category == "resolved-failure" })

        let fullReport = RunAudit.analyze(appName: "Atlas", limit: 10, includeResolved: true, apps: [], base: root)
        let resolved = fullReport.findings.filter { $0.category == "resolved-failure" }
        #expect(resolved.count == 2)
        #expect(resolved.allSatisfy { $0.severity == .low })
    }

    @Test("RunAudit.pruneDerivedData cleans legacy worktree caches and preserves retryable archive")
    func pruneCleansWorktreeArtifactsSafely() throws {
        let root = try makeTempDir("prune-artifacts")
        defer { try? FileManager.default.removeItem(at: root) }

        let repo = root.appendingPathComponent("repo", isDirectory: true)
        let derived = repo.appendingPathComponent(".shipyard/DerivedData", isDirectory: true)
        let legacyDerived = repo.appendingPathComponent(".shipyard/worktree/.shipyard/DerivedData", isDirectory: true)
        let exportDir = repo.appendingPathComponent(".shipyard/worktree/.shipyard/export", isDirectory: true)
        let archiveDir = repo.appendingPathComponent(".shipyard/worktree/.shipyard/App.xcarchive", isDirectory: true)
        for dir in [derived, legacyDerived, exportDir, archiveDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 0x41, count: 1024).write(to: dir.appendingPathComponent("blob.bin"))
        }

        let entry = AppEntry(
            name: "PruneApp",
            repoPath: repo.path,
            project: "App.xcodeproj",
            scheme: "App",
            xcconfig: "Config.xcconfig",
            exportOptions: "Export.plist",
            asc: ASCConfig(appId: "1", issuerId: "2")
        )

        // With a failed run that has archivedCommit, App.xcarchive is preserved.
        let failed = try RunStore.startRun(appName: "PruneApp", repoPath: repo.path, mode: .ship, source: "cli", buildNumber: 3, base: root)
        failed.noteArchived(commit: "abc1234", build: 3)
        failed.failStep(.upload, error: "Network drop")

        let freedFirst = try RunAudit.pruneDerivedData(for: entry, base: root)
        #expect(freedFirst == 3072)
        #expect(!FileManager.default.fileExists(atPath: derived.path))
        #expect(!FileManager.default.fileExists(atPath: legacyDerived.path))
        #expect(!FileManager.default.fileExists(atPath: exportDir.path))
        #expect(FileManager.default.fileExists(atPath: archiveDir.path))

        // After a succeeded run in a newer second, App.xcarchive is pruned too.
        Thread.sleep(forTimeInterval: 1.05)
        let ok = try RunStore.startRun(appName: "PruneApp", repoPath: repo.path, mode: .ship, source: "cli", buildNumber: 3, base: root)
        ok.finish(status: .succeeded)

        let freedSecond = try RunAudit.pruneDerivedData(for: entry, base: root)
        #expect(freedSecond == 1024)
        #expect(!FileManager.default.fileExists(atPath: archiveDir.path))
    }

    @Test("ReleaseEngine.verifyTestConfiguration catches device-family and empty-scheme mismatches")
    func verifyTestConfigurationCatchesMismatches() throws {
        let root = try makeTempDir("doctor-test-config")
        defer { try? FileManager.default.removeItem(at: root) }

        let proj = root.appendingPathComponent("App.xcodeproj", isDirectory: true)
        let schemesDir = proj.appendingPathComponent("xcshareddata/xcschemes", isDirectory: true)
        try FileManager.default.createDirectory(at: schemesDir, withIntermediateDirectories: true)

        // iPad-only pbxproj
        try "TARGETED_DEVICE_FAMILY = 2;\n".write(
            to: proj.appendingPathComponent("project.pbxproj"),
            atomically: true,
            encoding: .utf8
        )
        // Scheme with an enabled test target
        let schemeURL = schemesDir.appendingPathComponent("App.xcscheme")
        try "<Scheme><TestAction><Testables><TestableReference skipped=\"NO\"></TestableReference></Testables></TestAction></Scheme>".write(
            to: schemeURL,
            atomically: true,
            encoding: .utf8
        )

        var entry = AppEntry(
            name: "PadApp",
            repoPath: root.path,
            project: "App.xcodeproj",
            scheme: "App",
            xcconfig: "",
            exportOptions: "Export.plist",
            simulatorName: "iPhone 17 Pro",
            asc: ASCConfig(appId: "1", issuerId: "2")
        )

        // iPhone simulator against iPad-only project fails
        #expect(throws: Error.self) {
            try ReleaseEngine.verifyTestConfiguration(entry: entry)
        }

        // Switching to an iPad simulator passes
        entry.simulatorName = "iPad Pro 13-inch (M4)"
        let okMsg = try ReleaseEngine.verifyTestConfiguration(entry: entry)
        #expect(okMsg.contains("families 2"))

        // Empty <Testables> is fine when the project has no test target, and an error when it has one
        try "<Scheme><TestAction><Testables></Testables></TestAction></Scheme>".write(
            to: schemeURL,
            atomically: true,
            encoding: .utf8
        )
        #expect(try ReleaseEngine.verifyTestConfiguration(entry: entry).contains("skips them"))
        try "TARGETED_DEVICE_FAMILY = 2;\nproductType = \"com.apple.product-type.bundle.unit-test\";\n".write(
            to: proj.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8
        )
        #expect(throws: Error.self) {
            try ReleaseEngine.verifyTestConfiguration(entry: entry)
        }

        // Setting custom testCommand bypasses Xcode scheme/device checks
        entry.simulatorName = "iPhone 17 Pro"
        entry.testCommand = "swift test"
        let customMsg = try ReleaseEngine.verifyTestConfiguration(entry: entry)
        #expect(customMsg.contains("custom testCommand"))
    }
}
