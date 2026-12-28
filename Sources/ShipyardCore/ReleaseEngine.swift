import Foundation

public struct ReleaseOptions: Sendable {
    public var skipTests: Bool
    public var resumeBuildNumber: Int?
    public var versionOverride: String?
    public var noPush: Bool
    /// Pick up after the last failed run: skip the tests, and the archive, that already passed for this commit.
    public var retryFailedRun: Bool
    public var source: String // "gui" | "cli"
    public var runStoreBase: URL

    public init(
        skipTests: Bool = false,
        resumeBuildNumber: Int? = nil,
        versionOverride: String? = nil,
        noPush: Bool = false,
        retryFailedRun: Bool = false,
        source: String = "cli",
        runStoreBase: URL = RunStore.defaultBaseDirectory
    ) {
        self.skipTests = skipTests
        self.resumeBuildNumber = resumeBuildNumber
        self.versionOverride = versionOverride
        self.noPush = noPush
        self.retryFailedRun = retryFailedRun
        self.source = source
        self.runStoreBase = runStoreBase
    }

}

/// What a run will do, decided in preflight before Xcode starts.
public struct ReleasePlan: Equatable, Sendable {
    public var buildNumber: Int
    public var version: String
    /// Steps this run will not repeat.
    public var skipped: Set<RunStep>
    /// Why, one line each, for the log.
    public var notes: [String]

    public init(buildNumber: Int, version: String, skipped: Set<RunStep> = [], notes: [String] = []) {
        self.buildNumber = buildNumber
        self.version = version
        self.skipped = skipped
        self.notes = notes
    }

    /// The first step that will run. `.live` means only the hooks and the push are left.
    public var firstPhase: ReleasePhase {
        if !skipped.contains(.tests) { return .testing }
        if !skipped.contains(.archive) { return .archiving }
        if !skipped.contains(.upload) { return .uploading }
        if !skipped.contains(.distribute) { return .processing }
        return .live
    }
}

public struct ReleaseObserver: Sendable {
    public var onSnapshot: @Sendable (QueueSnapshot) -> Void
    public var onPlan: @Sendable (ReleasePlan) -> Void
    public var onPhase: @Sendable (ReleasePhase, String, Int?) -> Void
    public var onTestsRun: @Sendable (Int) -> Void
    /// The Tests step was skipped, and why: `RunRecord.testsSkipped`.
    public var onTestsSkipped: @Sendable (String) -> Void
    public var onLog: @Sendable (String) -> Void
    public var onProcess: @Sendable (Process?) -> Void

    public init(
        onSnapshot: @escaping @Sendable (QueueSnapshot) -> Void = { _ in },
        onPlan: @escaping @Sendable (ReleasePlan) -> Void = { _ in },
        onPhase: @escaping @Sendable (ReleasePhase, String, Int?) -> Void = { _, _, _ in },
        onTestsRun: @escaping @Sendable (Int) -> Void = { _ in },
        onTestsSkipped: @escaping @Sendable (String) -> Void = { _ in },
        onLog: @escaping @Sendable (String) -> Void = { _ in },
        onProcess: @escaping @Sendable (Process?) -> Void = { _ in }
    ) {
        self.onSnapshot = onSnapshot
        self.onPlan = onPlan
        self.onPhase = onPhase
        self.onTestsRun = onTestsRun
        self.onTestsSkipped = onTestsSkipped
        self.onLog = onLog
        self.onProcess = onProcess
    }
}

public struct DoctorResult: Sendable {
    public let snapshot: QueueSnapshot
    public let ascReport: ASCPreflightReport
    public let run: RunRecord
}

public enum ReleaseEngine {
    public static func doctor(
        entry: AppEntry,
        source: String = "cli",
        runStoreBase: URL = RunStore.defaultBaseDirectory,
        onLog: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> DoctorResult {
        let active = try RunStore.startRun(
            appName: entry.name,
            repoPath: entry.repoPath,
            mode: .doctor,
            source: source,
            base: runStoreBase
        )
        let emit: @Sendable (String) -> Void = { msg in
            active.log(msg)
            onLog(msg)
        }

        active.beginStep(.preflight, detail: "Checking config, git queue, and App Store Connect")
        do {
            try verifyConfigPaths(entry: entry)
            emit("Config paths verified")
            let testCheck = try verifyTestConfiguration(entry: entry)
            emit("Test config: \(testCheck)")
            emit(UploadKey.summary(try UploadKey.find(issuerId: entry.asc.issuerId)))

            let snap = try GitQueue.load(for: entry, fetch: true)
            active.updateBuildInfo(buildNumber: snap.nextBuild, version: snap.version, commit: snap.commit)
            emit("Queue: origin/\(entry.branch) @ \(snap.commit) · lastBuild=\(snap.lastBuild) -> nextBuild=\(snap.nextBuild) (v\(snap.version)) · \(snap.changes.count) changes, \(snap.internalCommits) internal")

            let asc = try AppStoreConnectClient(config: entry.asc, onLog: { active.log($0) })
            let report = try await asc.preflight(groupName: entry.asc.betaGroup)
            emit("ASC app: \(report.appName) (\(report.bundleId), locale=\(report.primaryLocale))")
            emit("ASC beta group: \(report.betaGroupName) (id=\(report.betaGroupId))")
            if let ver = report.latestBuildVersion {
                emit("ASC latest build: \(ver) (processing=\(report.latestBuildProcessingState ?? "nil"), external=\(report.latestBuildExternalState ?? "nil"))")
            } else {
                emit("ASC latest build: none yet")
            }
            for ep in report.checkedEndpoints {
                emit("  verified \(ep)")
            }
            active.completeStep(.preflight, detail: "ASC OK, latest build \(report.latestBuildVersion ?? "none")")
            active.finish(status: .succeeded)
            return DoctorResult(snapshot: snap, ascReport: report, run: active.record)
        } catch {
            active.failStep(.preflight, error: error.localizedDescription)
            throw error
        }
    }

    /// Runs a release.
    @discardableResult
    public static func execute(
        entry: AppEntry,
        mode: RunMode,
        options: ReleaseOptions = ReleaseOptions(),
        observer: ReleaseObserver = ReleaseObserver()
    ) async throws -> RunRecord {
        return try await executeRun(entry: entry, mode: mode, options: options, observer: observer)
    }


    private static func executeRun(
        entry: AppEntry,
        mode: RunMode,
        options requested: ReleaseOptions,
        observer: ReleaseObserver
    ) async throws -> RunRecord {
        var options = requested
        if entry.skipsTests { options.skipTests = true }
        let lock = try RepoLock.acquire(repoPath: entry.repoPath, source: options.source)
        defer { lock.release() }

        let sleepGuard = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
            reason: "Shipyard \(mode.rawValue) for \(entry.name)"
        )
        defer { ProcessInfo.processInfo.endActivity(sleepGuard) }

        let active = try RunStore.startRun(
            appName: entry.name,
            repoPath: entry.repoPath,
            mode: mode,
            source: options.source,
            base: options.runStoreBase
        )
        lock.setRunId(active.record.id)
        active.setPlanning(true)
        let emit: @Sendable (String) -> Void = { msg in
            active.log(msg)
            observer.onLog(msg)
        }
        let emitPhase: @Sendable (ReleasePhase, String, Int?, Int?) -> Void = { phase, status, pct, tests in
            active.updateLive(phase: phase, status: status, percent: pct, testsRun: tests)
            if let tests { observer.onTestsRun(tests) }
            observer.onPhase(phase, status, pct)
        }
        var currentStep: RunStep = .preflight
        var archiveSettings: (project: String, config: String?)?
        var remoteLock: RemoteReleaseLock?
        func releaseCoordination() async {
            guard let remoteLock else { return }
            do {
                // Cleanup must run even when the caller cancelled while waiting on Xcode or Apple.
                try await Task.detached { try await remoteLock.release() }.value
                emit("Released \(remoteLock.ref).")
            } catch {
                emit("Release lock cleanup warning: check \(remoteLock.ref) at \(remoteLock.tip) on origin. \(error.localizedDescription)")
            }
        }

        // What an earlier unfinished run proved stays true for this one, even if this one stops before its own tests:
        // which commit passed the tests, and which commit and build the archive on disk holds.
        let previous = RunStore.previousRun(appName: entry.name, excluding: active.record.id, base: options.runStoreBase)
        if mode != .dryRun, let unfinished = previous, unfinished.status != .succeeded {
            active.noteTested(commit: unfinished.testedCommit)
            active.noteArchived(commit: unfinished.archivedCommit, build: unfinished.archivedBuild)
        }

        do {
            // 1. PREFLIGHT (fail fast before touching Xcode)
            currentStep = .preflight
            active.beginStep(.preflight, detail: "Refreshing git and checking App Store Connect")
            emitPhase(.testing, "Preflight: checking git and App Store Connect…", 2, 0)
            if entry.coordinateReleases?.enabled != true || mode == .dryRun { try verifyConfigPaths(entry: entry) }
            var uploadKey = try UploadKey.find(issuerId: entry.asc.issuerId)
            emit(UploadKey.summary(uploadKey))
            var releaseEntry = entry
            let revision: String
            if mode == .ship || mode == .resume {
                let initial = try GitQueue.releaseRevision(for: entry)
                if try coordinatedEntry(local: entry, at: initial) != nil {
                    let ownership = try await RemoteReleaseLock.acquire(for: entry) { message in
                        emit(message)
                        emitPhase(.testing, message, 2, nil)
                    }
                    remoteLock = ownership
                    emit("Acquired \(ownership.ref) at \(ownership.tip).")
                    try Task.checkCancellation()
                    try await ownership.verifyOwnership()
                    revision = try GitQueue.releaseRevision(for: entry)
                    guard let pushed = try coordinatedEntry(local: entry, at: revision) else {
                        throw RemoteReleaseLock.Failure("Release coordination changed while waiting. Refresh the app's config before shipping.")
                    }
                    releaseEntry = pushed
                    options.skipTests = requested.skipTests || pushed.skipsTests
                    if pushed.asc.issuerId != entry.asc.issuerId {
                        uploadKey = try UploadKey.find(issuerId: pushed.asc.issuerId)
                        emit(UploadKey.summary(uploadKey))
                    }
                } else {
                    revision = initial
                }
            } else {
                revision = try GitQueue.releaseRevision(for: entry)
            }
            let signIn = uploadKey?.xcodebuildArguments ?? []

            let snap = try GitQueue.snapshot(for: releaseEntry, at: revision, runStoreBase: options.runStoreBase)

            let asc = try AppStoreConnectClient(config: releaseEntry.asc, onLog: { active.log($0) })
            let preflight = try await asc.preflight(groupName: releaseEntry.asc.betaGroup)
            let ascLatest: Int
            if remoteLock != nil {
                ascLatest = try await asc.latestUploadedBuildNumber() ?? 0
            } else {
                ascLatest = (try? await asc.latestUploadedBuildNumber()) ?? 0
            }

            let plan = try Self.plan(
                mode: mode,
                options: options,
                snapshot: snap,
                ascLatest: ascLatest,
                isAscLatestRejected: Self.isRejected(preflight, build: ascLatest),
                previous: previous,
                archiveExists: FileManager.default.fileExists(atPath: Self.archivePath(inRepo: entry.repoPath))
            )
            let version = plan.version
            if let remoteLock, remoteLock.waited,
               let shipped = try await publishedBuild(for: releaseEntry, snapshot: snap, lock: remoteLock, plan: plan),
               try await asc.isLive(buildNumber: shipped, version: version, group: preflight) {
                let message = "Build \(shipped) (\(version)) is already live in \(releaseEntry.asc.betaGroup)."
                let duplicate = recordDuplicate(active, build: shipped, version: version, commit: snap.commit, message: message)
                observer.onSnapshot(snap)
                observer.onPlan(duplicate)
                emit(message)
                await releaseCoordination()
                emitPhase(.live, message, 100, nil)
                active.finish(status: .succeeded)
                return active.record
            }
            let buildNumber = plan.buildNumber
            let alreadyCompleted = plan.skipped
            plan.notes.forEach(emit)
            active.notePlan(plan)
            observer.onPlan(plan)

            // A retry can finish an upload made from an older checkout. Hooks and the
            // build bump use today's branch, but only the original source went to Apple.
            let archiveSource: String?
            if alreadyCompleted.contains(.upload) {
                archiveSource = GitQueue.uploadedSource(
                    for: releaseEntry, build: buildNumber, at: snap.sourceCommit, runStoreBase: options.runStoreBase
                )
                active.noteArchived(commit: archiveSource, build: archiveSource == nil ? nil : buildNumber)
                if archiveSource == nil {
                    emit("No verified source for build \(buildNumber). Keeping the previous queue intact.")
                }
            } else {
                archiveSource = snap.sourceCommit
            }
            let built = try archiveSource.map { source in
                source == snap.sourceCommit ? snap : try GitQueue.snapshot(for: releaseEntry, at: source, runStoreBase: options.runStoreBase)
            }
            if let built { observer.onSnapshot(built) }
            active.updateBuildInfo(buildNumber: buildNumber, version: version, commit: built?.commit ?? "")
            emit("Preflight OK: \(preflight.appName), group=\(preflight.betaGroupName), build=\(buildNumber) (v\(version), git=\(snap.lastBuild), asc=\(ascLatest))")
            active.completeStep(.preflight, detail: "build \(buildNumber) v\(version)")

            // 2. WORKTREE
            currentStep = .worktree
            active.beginStep(.worktree, detail: "origin/\(entry.branch)")
            let worktree = try GitQueue.prepareWorktree(for: entry, at: snap.sourceCommit)
            let activeEntry = remoteLock == nil ? AppConfigLoader.loadEntry(inDirectory: worktree, fallback: entry) : releaseEntry
            if mode != .dryRun, !options.noPush { try checkAfterShip(local: entry, pushed: activeEntry) }
            var copiedLocalConfigs = Self.copyLocalXCConfigs(fromRepo: entry.repoPath, toWorktree: worktree, xcconfigRel: activeEntry.xcconfig)
            if activeEntry.xcconfig.isEmpty {
                copiedLocalConfigs += Self.copyIgnoredLocalXCConfigs(fromRepo: entry.repoPath, toWorktree: worktree)
            }
            if !copiedLocalConfigs.isEmpty {
                emit("Copied local xcconfig(s) into worktree: \(copiedLocalConfigs.joined(separator: ", "))")
            }
            emit("Worktree ready at \(worktree) (origin/\(entry.branch) @ \(snap.commit))")

            let xcconfigFull = activeEntry.xcconfig.isEmpty
                ? nil
                : (worktree as NSString).appendingPathComponent(activeEntry.xcconfig)
            let afterShip = activeEntry.afterShip ?? .push
            let bumpedPaths = try raiseBuildNumber(in: worktree, entry: activeEntry, to: buildNumber)
            // A project git ignores is missing from a clean checkout, or left over from the last run and out of date.
            if let spec = activeEntry.buildNumberFile, !GitQueue.isTracked("\(activeEntry.project)/project.pbxproj", in: worktree) {
                try await runProcess(
                    "/usr/bin/env", args: ["xcodegen", "generate", "--spec", (worktree as NSString).appendingPathComponent(spec)],
                    cwd: worktree, displayCommand: "xcodegen", activeRun: active, observer: observer
                ) { _ in }
                emit("Generated \(activeEntry.project) from \(spec)")
            }
            // The refreshed manifest can reference paths absent from the waiting checkout.
            // XcodeGen projects and local signing settings are only available here.
            if remoteLock != nil { try verifyConfigPaths(entry: activeEntry, in: worktree) }
            active.completeStep(.worktree, detail: worktree)

            let projFull = (worktree as NSString).appendingPathComponent(activeEntry.project)
            let derived = (activeEntry.repoPath as NSString).appendingPathComponent(".shipyard/DerivedData")

            // 3. TESTS
            currentStep = .tests
            if options.skipTests {
                let why = requested.skipTests ? "--skip-tests" : "turned off in release.json"
                active.skipStep(.tests, detail: why)
                emit("Skipping tests (\(why))")
            } else if alreadyCompleted.contains(.tests) {
                active.skipStep(.tests, detail: previous?.testsSkipped ?? "Already completed in resumed run")
            } else if let customTest = activeEntry.testCommand, !customTest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                active.beginStep(.tests, detail: customTest)
                emitPhase(.testing, "Running \(activeEntry.name) tests…", 8, 0)
                var testCount = 0
                try await runProcess(
                    "/bin/zsh",
                    args: ["-lc", customTest],
                    cwd: worktree,
                    displayCommand: "tests",
                    activeRun: active,
                    observer: observer
                ) { line in
                    if (line.contains("Test Case '") || line.contains("Test \"") || line.contains("✔ Test "))
                        && (line.contains("passed") || line.contains("failed")) {
                        testCount += 1
                        let pct = min(96, 8 + Int(Double(testCount) / 1.8))
                        emitPhase(.testing, "Running tests (\(testCount) completed)…", pct, testCount)
                    }
                    if line.contains("Test Suite '") || line.contains("error:") || line.contains("✔ ") || line.contains("✘ ") || line.contains("** TEST") {
                        observer.onLog(line)
                    }
                }
                active.completeStep(.tests, detail: testCount > 0 ? "\(testCount) test cases" : "Passed")
                active.noteTested(commit: snap.commit)
            } else if try !Self.hasTestsToRun(entry: activeEntry, in: worktree) {
                // Not noted as tested: a retry looks again.
                let packages = ProjectReader.testedPackages(in: worktree)
                active.skipStep(.tests, detail: RunRecord.noTests(packages: packages))
                emit("Skipping tests: the \(activeEntry.scheme) scheme has none, and the project has no test target.")
                if !packages.isEmpty { emit(Self.packageTestsNote(packages)) }
                if let skipped = active.record.testsSkipped { observer.onTestsSkipped(skipped) }
            } else {
                let gardenPath = (worktree as NSString).appendingPathComponent(".claude/skills/xcode-garden/garden.py")
                let useGarden = FileManager.default.fileExists(atPath: gardenPath)
                let (testExe, testArgs, stepDetail) = Self.testCommand(
                    entry: activeEntry,
                    projectPath: projFull,
                    derivedDataPath: derived,
                    gardenPath: useGarden ? gardenPath : nil
                )
                active.beginStep(.tests, detail: stepDetail)
                emitPhase(.testing, "Running \(activeEntry.scheme) tests…", 8, 0)
                let resultsFolder = (derived as NSString).appendingPathComponent("Logs/Test")
                let earlierResults = TestReport.bundles(in: resultsFolder)
                var testCount = 0
                try await runProcess(
                    testExe,
                    args: testArgs,
                    cwd: worktree,
                    displayCommand: "xcodebuild",
                    failureDetail: { TestReport.newest(in: resultsFolder, since: earlierResults)?.detail },
                    activeRun: active,
                    observer: observer
                ) { line in
                    if line.contains("Test Case '") && (line.contains("passed") || line.contains("failed")) {
                        testCount += 1
                        let pct = min(96, 8 + Int(Double(testCount) / 1.8))
                        emitPhase(.testing, "Running tests (\(testCount) completed)…", pct, testCount)
                    }
                    if line.contains("Test Suite '") || line.contains("error:") || line.contains("** TEST") {
                        observer.onLog(line)
                    }
                }
                active.completeStep(.tests, detail: "\(testCount) test cases")
                active.noteTested(commit: snap.commit)
            }

            // 4. ARCHIVE
            currentStep = .archive
            let archivePath = (worktree as NSString).appendingPathComponent(".shipyard/App.xcarchive")
            if alreadyCompleted.contains(.archive) {
                // A retry is about to upload an archive an earlier run made: check it again.
                if !alreadyCompleted.contains(.upload) {
                    do {
                        try await checkArchive(archivePath, build: buildNumber, entry: activeEntry, worktree: worktree, activeRun: active, observer: observer)
                    } catch let error as ProcessError {
                        active.noteArchived(commit: nil, build: nil) // the next retry makes a new one
                        throw error
                    }
                }
                active.skipStep(.archive, detail: "Already completed in resumed run")
            } else {
                active.beginStep(.archive, detail: "Release build \(buildNumber)")
                emitPhase(.archiving, "Archiving Release build \(buildNumber)…", 10, nil)
                try? FileManager.default.removeItem(atPath: archivePath)
                if mode != .dryRun { active.noteArchived(commit: nil, build: nil) } // the old archive is gone
                var compileSteps = 0
                archiveSettings = (projFull, xcconfigFull)
                var archiveArgs = [
                    "archive",
                ] + activeEntry.containerArguments(in: worktree) + [
                    "-scheme", activeEntry.scheme,
                    "-configuration", "Release",
                ]
                if let xcconfigFull {
                    archiveArgs += ["-xcconfig", xcconfigFull]
                }
                archiveArgs += [
                    "-destination", "generic/platform=iOS",
                    "-archivePath", archivePath, "-derivedDataPath", derived,
                    "-allowProvisioningUpdates",
                ] + signIn
                try await runProcess(
                    "/usr/bin/xcodebuild",
                    args: archiveArgs,
                    cwd: worktree,
                    activeRun: active,
                    observer: observer
                ) { line in
                    if line.hasPrefix("CompileSwift") || line.hasPrefix("SwiftCompile") || line.hasPrefix("Ld ") || line.hasPrefix("CodeSign") {
                        compileSteps += 1
                        let pct = min(96, 10 + Int(Double(compileSteps) / 2.4))
                        emitPhase(.archiving, "Archiving build \(buildNumber)…", pct, nil)
                    }
                    if line.contains("error:") || line.contains("** ARCHIVE") {
                        observer.onLog(line)
                    }
                }
                if activeEntry.hooks?.archiveCheckCommand != nil {
                    emitPhase(.archiving, "Checking the archive of build \(buildNumber)…", 97, nil)
                }
                // Before the step counts as done, so Retry never reuses an archive that failed its check.
                try await checkArchive(archivePath, build: buildNumber, entry: activeEntry, worktree: worktree, activeRun: active, observer: observer)
                active.completeStep(.archive, detail: "Archive succeeded")
                if mode != .dryRun { active.noteArchived(commit: snap.sourceCommit, build: buildNumber) }
            }

            // 5. UPLOAD (or local export for dry-run)
            currentStep = .upload
            let resolvedTeamID = Self.resolveDevelopmentTeam(
                worktree: worktree,
                xcconfigRel: activeEntry.xcconfig,
                projectRel: activeEntry.project
            )
            if mode == .dryRun {
                active.beginStep(.upload, detail: "Local IPA export (dry-run, no upload)")
                emitPhase(.uploading, "Exporting local IPA (dry-run)…", 50, nil)
                let origPlistPath = try Self.exportOptionsPath(entry: activeEntry, worktree: worktree, teamID: resolvedTeamID)
                let dryPlistPath = try Self.prepareExportOptionsPlist(
                    origPath: origPlistPath,
                    worktree: worktree,
                    teamID: resolvedTeamID,
                    dryRun: true
                )

                let exportDir = (worktree as NSString).appendingPathComponent(".shipyard/export-dryrun")
                try? FileManager.default.removeItem(atPath: exportDir)
                try await runProcess(
                    "/usr/bin/xcodebuild",
                    args: [
                        "-exportArchive", "-archivePath", archivePath,
                        "-exportOptionsPlist", dryPlistPath, "-exportPath", exportDir,
                        "-allowProvisioningUpdates"
                    ] + signIn,
                    cwd: worktree,
                    activeRun: active,
                    observer: observer
                ) { line in
                    if line.contains("error:") || line.contains("EXPORT") {
                        observer.onLog(line)
                    }
                }
                let exportedItems = (try? FileManager.default.contentsOfDirectory(atPath: exportDir)) ?? []
                emit("Local IPA export succeeded: \(exportedItems.joined(separator: ", "))")
                active.completeStep(.upload, detail: "Dry-run local export: \(exportedItems.joined(separator: ", "))")

                // Reset worktree so dry-run leaves zero dirty state
                _ = try? GitQueue.runGit(in: worktree, ["reset", "--hard", "origin/\(activeEntry.branch)"])
                _ = try? GitQueue.runGit(in: worktree, ["clean", "-fd"])

                active.finish(status: .succeeded)
                return active.record
            }

            let uploadMessage = GitQueue.uploadMessage(build: buildNumber, archive: archiveSource, previousBase: snap.queueBase)
            try Task.checkCancellation()
            try await remoteLock?.verifyOwnership()
            if alreadyCompleted.contains(.upload) {
                active.skipStep(.upload, detail: "Build \(buildNumber) already uploaded")
                if afterShip.commits { try commitIfChanged(in: worktree, paths: bumpedPaths, message: uploadMessage, log: emit) }
            } else {
                active.beginStep(.upload, detail: "Uploading build \(buildNumber) to App Store Connect")
                emitPhase(.uploading, "Uploading build \(buildNumber) to App Store Connect…", 5, nil)
                let origPlistPath = try Self.exportOptionsPath(entry: activeEntry, worktree: worktree, teamID: resolvedTeamID)
                let exportPlist = try Self.prepareExportOptionsPlist(
                    origPath: origPlistPath,
                    worktree: worktree,
                    teamID: resolvedTeamID,
                    dryRun: false
                )
                let exportDir = (worktree as NSString).appendingPathComponent(".shipyard/export")
                try? FileManager.default.removeItem(atPath: exportDir)
                try await runProcess(
                    "/usr/bin/xcodebuild",
                    args: [
                        "-exportArchive", "-archivePath", archivePath,
                        "-exportOptionsPlist", exportPlist, "-exportPath", exportDir,
                        "-allowProvisioningUpdates"
                    ] + signIn,
                    cwd: worktree,
                    activeRun: active,
                    observer: observer
                ) { line in
                    if let r = line.range(of: #"Progress (\d+)%"#, options: .regularExpression),
                       let num = Int(line[r].replacingOccurrences(of: "Progress ", with: "").replacingOccurrences(of: "%", with: "")) {
                        emitPhase(.uploading, "Uploading to App Store Connect…", num, nil)
                    }
                    if line.contains("Progress ") || line.contains("error:") || line.contains("EXPORT") {
                        observer.onLog(line)
                    }
                }
                emit("Uploaded build \(buildNumber) (v\(version)).")
                if afterShip.commits { try commitIfChanged(in: worktree, paths: bumpedPaths, message: uploadMessage, log: emit) }
                active.completeStep(.upload, detail: "Uploaded build \(buildNumber)")
            }

            // 6. DISTRIBUTE & WAIT FOR APPROVAL
            currentStep = .distribute
            if alreadyCompleted.contains(.distribute) {
                active.skipStep(.distribute, detail: "Already live in \(activeEntry.asc.betaGroup)")
            } else {
                active.beginStep(.distribute, detail: "Submitting to \(activeEntry.asc.betaGroup)")
                emitPhase(.processing, "Connecting to App Store Connect…", 5, nil)
                try await asc.distributeAndWaitForApproval(
                    buildNumber: buildNumber,
                    version: version,
                    groupName: activeEntry.asc.betaGroup,
                    whatToTest: activeEntry.asc.whatToTest
                ) { stage, message in
                    emit("[\(stage.rawValue)] \(message)")
                    switch stage {
                    case .processing: emitPhase(.processing, message, 100, nil)
                    case .review:
                        active.noteReviewStarted()
                        emitPhase(.review, message, 100, nil)
                    case .live:
                        active.noteLive()
                        emitPhase(.live, message, 100, nil)
                    }
                }
                active.completeStep(.distribute, detail: "Live in \(activeEntry.asc.betaGroup)")
            }

            // 7. HOOKS (latest.json + postLiveCommand — strict, never swallowed)
            currentStep = .hooks
            if alreadyCompleted.contains(.hooks) {
                active.skipStep(.hooks, detail: "Already completed in resumed run")
            } else {
                active.beginStep(.hooks, detail: activeEntry.hooks?.postLiveCommand ?? "none")
                if let latestPath = activeEntry.hooks?.latestJsonPath, !afterShip.commits {
                    emit("Left \(latestPath) alone: this repo gets no commits from Shipyard.")
                } else if let latestPath = activeEntry.hooks?.latestJsonPath {
                    let fullLatest = (worktree as NSString).appendingPathComponent(latestPath)
                    let orig = try String(contentsOfFile: fullLatest, encoding: .utf8)
                    let updated = orig.replacingOccurrences(of: #""build":\s*[0-9]+"#, with: "\"build\": \(buildNumber)", options: .regularExpression)
                    if updated != orig {
                        try updated.write(toFile: fullLatest, atomically: true, encoding: .utf8)
                        try commitIfChanged(in: worktree, paths: [latestPath], message: "Offer TestFlight build \(buildNumber)", log: emit)
                    }
                }
                if let postCmd = activeEntry.hooks?.postLiveCommand, !postCmd.isEmpty {
                    emit("Running post-live hook…")
                    try await runProcess(
                        "/bin/zsh",
                        args: ["-lc", postCmd],
                        cwd: worktree,
                        activeRun: active,
                        observer: observer
                    ) { line in
                        observer.onLog(line)
                    }
                }
                active.completeStep(.hooks, detail: "Hooks succeeded")
            }

            // 8. PUSH (strict, with rebase abort on conflict)
            currentStep = .push
            if options.noPush {
                active.skipStep(.push, detail: "--no-push")
            } else if afterShip == .nothing {
                active.skipStep(.push, detail: "This repo is left alone")
            } else if afterShip == .tag {
                let tag = "testflight/\(buildNumber)"
                active.beginStep(.push, detail: tag)
                if let archiveSource {
                    try pushTag(build: buildNumber, at: archiveSource, from: worktree)
                    emit("Tagged \(tag).")
                    active.completeStep(.push, detail: "Tagged \(tag)")
                } else {
                    emit("Not tagged: this Mac has no record of the commit build \(buildNumber) came from.")
                    active.completeStep(.push, detail: "Not tagged")
                }
            } else if afterShip == .pullRequest {
                let head = "shipyard/build-\(buildNumber)"
                active.beginStep(.push, detail: head)
                // The tag keeps the queue right while the request is open, and however it is merged.
                if let archiveSource { try pushTag(build: buildNumber, at: archiveSource, from: worktree) }
                // Shipyard's own branch, so a retry may replace it.
                _ = try GitQueue.runGit(in: worktree, ["push", "-q", "--force", "origin", "HEAD:refs/heads/\(head)"])
                do {
                    try await runProcess(
                        "/usr/bin/env",
                        args: ["gh", "pr", "create", "--base", activeEntry.branch, "--head", head,
                               "--title", "TestFlight build \(buildNumber)",
                               "--body", "Raises the build number to \(buildNumber), which is live in TestFlight."],
                        cwd: worktree, displayCommand: "gh", activeRun: active, observer: observer
                    ) { observer.onLog($0) }
                    active.completeStep(.push, detail: "Pull request from \(head)")
                } catch let error as ProcessError {
                    // The build is live and the branch is up. Only the last click is missing.
                    emit("Pushed \(head), but couldn’t open the pull request: \(error.localizedDescription)")
                    active.completeStep(.push, detail: "Pushed \(head). Open the pull request yourself")
                }
            } else {
                active.beginStep(.push, detail: "origin/\(activeEntry.branch)")
                _ = try GitQueue.runGit(in: worktree, ["fetch", "-q", "origin", activeEntry.branch])
                do {
                    _ = try GitQueue.runGit(in: worktree, ["rebase", "origin/\(activeEntry.branch)"])
                } catch {
                    _ = try? GitQueue.runGit(in: worktree, ["rebase", "--abort"])
                    throw error
                }
                _ = try GitQueue.runGit(in: worktree, ["push", "-q", "origin", "HEAD:\(activeEntry.branch)"])
                emit("Pushed build \(buildNumber) to origin/\(activeEntry.branch).")
                active.completeStep(.push, detail: "Pushed to origin/\(activeEntry.branch)")
            }

            await releaseCoordination()
            emitPhase(.live, "Build \(buildNumber) (\(version)) is live in TestFlight", 100, nil)
            active.finish(status: .succeeded)
            return active.record
        } catch is CancellationError {
            await releaseCoordination()
            active.finish(status: .cancelled, error: "Cancelled by user")
            throw CancellationError()
        } catch {
            await releaseCoordination()
            let message = error.localizedDescription
            let missingGroups = currentStep == .archive ? archiveSettings.flatMap {
                AppGroupCheck.missing(in: message, project: $0.project, config: $0.config)
            } : nil
            active.failStep(currentStep, error: message, missingAppGroups: missingGroups)
            throw error
        }
    }

    /// Validate the local app identity against the manifest from the exact revision
    /// being shipped. Missing manifests still work for uncoordinated inline apps.
    static func coordinatedEntry(local: AppEntry, at revision: String) throws -> AppEntry? {
        let files = try GitQueue.runGit(in: local.repoPath, ["ls-tree", "--name-only", revision, "--", "release.json"])
        var pushed: AppEntry?
        if !files.isEmpty {
            let manifest = try GitQueue.runGit(in: local.repoPath, ["show", "\(revision):release.json"])
            let data = Data(manifest.utf8)
            struct Settings: Decodable { let coordinateReleases: ReleaseCoordination? }
            let settings: Settings
            do {
                settings = try JSONDecoder().decode(Settings.self, from: data)
            } catch {
                throw RemoteReleaseLock.Failure("Cannot check release coordination in origin/\(local.branch)/release.json. Fix the manifest before shipping.")
            }
            if settings.coordinateReleases?.enabled == true {
                do {
                    pushed = try JSONDecoder().decode(AppEntry.self, from: data)
                } catch {
                    throw RemoteReleaseLock.Failure("Cannot read coordinated app settings in origin/\(local.branch)/release.json.")
                }
            }
        }
        if local.coordinateReleases?.enabled != true, pushed == nil { return nil }
        guard var pushed, local.coordinateReleases == pushed.coordinateReleases,
              pushed.asc.appId == local.asc.appId, pushed.branch == local.branch else {
            throw RemoteReleaseLock.Failure("Local and pushed release coordination settings differ. Sync release.json before shipping.")
        }
        pushed.repoPath = local.repoPath
        return pushed
    }

    /// A tag must exist on origin and point to this exact source. A build bump
    /// must immediately follow the archived source, with at most Shipyard's
    /// optional metadata commit on top.
    static func publishedBuild(for app: AppEntry, snapshot: QueueSnapshot, lock: RemoteReleaseLock, plan: ReleasePlan) async throws -> Int? {
        let build = snapshot.lastBuild
        guard build > 0 else { return nil }
        // A run continuing an existing upload can only be satisfied by that exact build.
        if plan.skipped.contains(.upload), plan.buildNumber != build { return nil }
        if snapshot.queueBase == snapshot.sourceCommit,
           try await lock.publishedTag(build: build, at: snapshot.sourceCommit) {
            return build
        }
        return try hasPublishedBuildBump(for: app, snapshot: snapshot) ? build : nil
    }

    static func hasPublishedBuildBump(for app: AppEntry, snapshot: QueueSnapshot) throws -> Bool {
        let build = snapshot.lastBuild
        let repo = app.repoPath
        let tip = snapshot.sourceCommit
        let base = snapshot.queueBase
        guard !base.isEmpty, base != tip else { return false }
        let commits = try GitQueue.runGit(in: repo, ["rev-list", "--max-count=3", "\(base)..\(tip)"]).split(separator: "\n")
        guard (1...2).contains(commits.count), let bump = commits.last else { return false }
        let message = try GitQueue.runGit(in: repo, ["show", "-s", "--format=%P%n%B", String(bump)])
        guard message == base + "\n" + GitQueue.uploadMessage(build: build, archive: base, previousBase: "") else { return false }
        let changed = try GitQueue.changedPaths(in: repo, from: base, to: String(bump))
        // Git emits repo-relative names. Remove redundant separators and dot components
        // without resolving symlinks or guessing what a parent traversal refers to.
        func gitPath(_ path: String) -> String {
            guard !path.hasPrefix("/") else { return path }
            return path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
        }
        let buildFiles = Set([app.project + "/project.pbxproj", app.xcconfig, app.buildNumberFile ?? ""].map(gitPath))
        guard !changed.isEmpty, changed.allSatisfy(buildFiles.contains) else { return false }
        if commits.count == 2, let path = app.hooks?.latestJsonPath {
            let offer = try GitQueue.runGit(in: repo, ["show", "-s", "--format=%P%n%s", tip])
            let changed = try GitQueue.changedPaths(in: repo, from: String(bump), to: tip)
            return offer == "\(bump)\nOffer TestFlight build \(build)" && changed == [gitPath(path)]
        }
        return commits.count == 1
    }

    /// Runs the repo's `hooks.archiveCheckCommand` in the worktree, with the archive's path and build number in
    /// `SHIPYARD_ARCHIVE_PATH` and `SHIPYARD_BUILD_NUMBER`. Throws on a nonzero exit, with the last line it printed as the reason.
    static func checkArchive(
        _ archivePath: String,
        build: Int,
        entry: AppEntry,
        worktree: String,
        activeRun: ActiveRun,
        observer: ReleaseObserver
    ) async throws {
        guard let command = entry.hooks?.archiveCheckCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
              !command.isEmpty else { return }
        var lastLine: String?
        try await runProcess(
            "/bin/zsh",
            args: ["-lc", command],
            cwd: worktree,
            displayCommand: "archive check",
            environment: ["SHIPYARD_ARCHIVE_PATH": archivePath, "SHIPYARD_BUILD_NUMBER": String(build)],
            failureDetail: { lastLine },
            activeRun: activeRun,
            observer: observer
        ) { line in
            observer.onLog(line)
            let text = line.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { lastLine = text }
        }
        activeRun.log("Archive check passed.")
        observer.onLog("Archive check passed.")
    }

    /// Where the worktree keeps the archive between runs.
    static func archivePath(inRepo repoPath: String) -> String {
        (repoPath as NSString).appendingPathComponent(".shipyard/worktree/.shipyard/App.xcarchive")
    }

    /// True when Apple has turned down `build`, so waiting on it again cannot succeed.
    static func isRejected(_ report: ASCPreflightReport, build: Int) -> Bool {
        guard report.latestBuildVersion.flatMap(Int.init) == build else { return false }
        if let state = report.latestBuildProcessingState, ["INVALID", "FAILED"].contains(state) { return true }
        if let state = report.latestBuildExternalState, AppStoreConnectClient.failedStates.contains(state) { return true }
        return false
    }

    /// Decides the build number and which steps a run can skip.
    ///
    /// - An unfinished run (failed, stopped, or cut off by quitting) whose upload reached Apple is picked up where it stopped, as long as the branch has not moved
    ///   since (or `retryFailedRun` asks for that run by name). A moved branch gets the next build: the uploaded one lacks the new commits.
    /// - With `retryFailedRun`, a failed run on the same commit passes on its tests, and its archive when the build number still matches.
    /// - A build Apple rejected is never waited on again; the run makes the next number.
    static func plan(
        mode: RunMode,
        options: ReleaseOptions,
        snapshot snap: QueueSnapshot,
        ascLatest: Int,
        isAscLatestRejected: Bool,
        previous: RunRecord?,
        archiveExists: Bool
    ) throws -> ReleasePlan {
        var plan = ReleasePlan(buildNumber: 0, version: options.versionOverride ?? snap.version)
        // Failed, stopped, or cut off when the app quit. This run holds the repo lock,
        // so a record still marked running belongs to a run that is gone.
        let failed = previous.flatMap { $0.status == .succeeded ? nil : $0 }

        if mode == .resume {
            guard let build = options.resumeBuildNumber else {
                throw NSError(domain: "Shipyard", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing --build <N> for resume."])
            }
            plan.buildNumber = build
            plan.skipped = [.tests, .archive, .upload]
            return plan
        }

        if mode == .ship, let prev = failed,
           prev.buildNumber == ascLatest,
           prev.completedSteps.contains(.upload),
           !prev.completedSteps.contains(.push) {
            if isAscLatestRejected {
                plan.notes.append("Apple rejected build \(ascLatest). Making the next build instead of waiting on it again.")
            } else if prev.commit != snap.commit, !options.retryFailedRun {
                plan.notes.append("Build \(ascLatest) was uploaded from \(prev.commit) and never went live. The branch is now at \(snap.commit), so this run makes the next build.")
            } else {
                plan.buildNumber = prev.buildNumber
                plan.skipped = Set(prev.completedSteps).intersection([.tests, .archive, .upload, .distribute, .hooks])
                plan.notes.append("Resuming previous \(prev.status == .failed ? "failed" : "unfinished") run \(prev.id) for already-uploaded build \(prev.buildNumber) (completed: \(prev.completedSteps.map(\.rawValue).joined(separator: ", ")))")
                return plan
            }
        }

        plan.buildNumber = max(snap.lastBuild, ascLatest) + 1
        if mode == .ship, options.retryFailedRun, let prev = failed {
            if let tested = prev.testedCommit, tested == snap.commit {
                plan.skipped.insert(.tests)
                plan.notes.append("Tests already passed for \(snap.commit) in run \(prev.id). Not running them again.")
                if prev.archivedCommit == snap.sourceCommit || prev.archivedCommit == snap.commit,
                   prev.archivedBuild == plan.buildNumber, archiveExists {
                    plan.skipped.insert(.archive)
                    plan.notes.append("Reusing the archive of build \(plan.buildNumber) from run \(prev.id).")
                }
            } else if prev.testedCommit != nil {
                plan.notes.append("The failed run tested \(prev.testedCommit ?? ""). The branch is now at \(snap.commit), so the tests run again.")
            }
        }
        if options.skipTests { plan.skipped.insert(.tests) }
        return plan
    }

    /// Marks the commit a build came from. Safe to run again.
    static func pushTag(build: Int, at commit: String, from worktree: String) throws {
        let tag = "testflight/\(build)"
        let existing = try? GitQueue.runGit(in: worktree, ["rev-parse", "--verify", "-q", "refs/tags/\(tag)^{commit}"])
        if existing != commit {
            _ = try GitQueue.runGit(in: worktree, ["tag", "-a", tag, "-m", "TestFlight build \(build)", commit])
        }
        _ = try GitQueue.runGit(in: worktree, ["push", "-q", "origin", "refs/tags/\(tag)"])
    }

    /// A run follows the branch's `release.json`. If this Mac's copy says something else about git, neither is safe to guess.
    static func checkAfterShip(local: AppEntry, pushed: AppEntry) throws {
        let here = local.afterShip ?? .push, there = pushed.afterShip ?? .push
        guard here != there else { return }
        throw NSError(domain: "Shipyard", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "release.json on this Mac sets afterShip to \(here.rawValue), but origin/\(local.branch) has \(there.rawValue). Push or pull release.json, then ship."
        ])
    }

    static func recordDuplicate(_ active: ActiveRun, build: Int, version: String, commit: String, message: String) -> ReleasePlan {
        // A previous local archive is not evidence of what the other Mac uploaded.
        active.noteArchived(commit: nil, build: nil)
        let skipped = Set(RunStep.allCases.filter { $0 != .preflight })
        let plan = ReleasePlan(buildNumber: build, version: version, skipped: skipped, notes: [message])
        active.notePlan(plan)
        active.updateBuildInfo(buildNumber: build, version: version, commit: commit)
        active.completeStep(.preflight, detail: message)
        for step in RunStep.allCases where skipped.contains(step) { active.skipStep(step, detail: message) }
        return plan
    }

    static func verifyConfigPaths(entry: AppEntry, in worktree: String? = nil) throws {
        let root = (worktree ?? entry.repoPath) as NSString
        let fm = FileManager.default
        var required: [(String, String)] = [("project", entry.project)]
        if !entry.exportOptions.isEmpty { required.append(("exportOptions", entry.exportOptions)) }
        if let workspace = entry.workspace, !workspace.isEmpty { required.append(("workspace", workspace)) }
        if let spec = entry.buildNumberFile, !spec.isEmpty { required.append(("buildNumberFile", spec)) }
        if !entry.xcconfig.isEmpty {
            required.append(("xcconfig", entry.xcconfig))
        }
        for (label, rel) in required {
            let full = root.appendingPathComponent(rel)
            guard fm.fileExists(atPath: full) else {
                throw NSError(domain: "Shipyard", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Missing \(label) at \(full)"
                ])
            }
        }
        if let latestRel = entry.hooks?.latestJsonPath {
            let full = root.appendingPathComponent(latestRel)
            guard fm.fileExists(atPath: full) else {
                throw NSError(domain: "Shipyard", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Missing latestJsonPath at \(full)"
                ])
            }
        }
    }

    /// Validates that the configured simulator matches the project's TARGETED_DEVICE_FAMILY
    /// and that the shared scheme declares at least one enabled test target or test plan
    /// (skipped when `testCommand` overrides `xcodebuild test`).
    @discardableResult
    static func verifyTestConfiguration(entry: AppEntry) throws -> String {
        if entry.skipsTests { return "tests are off (runTests is false)" }
        if let custom = entry.testCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return "custom testCommand (\(custom))"
        }

        let projectFull = (entry.repoPath as NSString).appendingPathComponent(entry.project)
        let pbxPath = (projectFull as NSString).appendingPathComponent("project.pbxproj")
        var familySummary = ""
        if let pbx = try? String(contentsOfFile: pbxPath, encoding: .utf8) {
            let families = parseTargetedDeviceFamilies(pbx)
            if !families.isEmpty {
                let isIPadSim = entry.simulatorName.localizedCaseInsensitiveContains("ipad")
                if isIPadSim && !families.contains(2) {
                    throw NSError(domain: "Shipyard", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "simulatorName '\(entry.simulatorName)' is an iPad, but \(entry.project) only targets iPhone (TARGETED_DEVICE_FAMILY = \(families.sorted().map(String.init).joined(separator: ",")))."
                    ])
                }
                if !isIPadSim && !families.contains(1) {
                    throw NSError(domain: "Shipyard", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "simulatorName '\(entry.simulatorName)' is not an iPad, but \(entry.project) only targets iPad (TARGETED_DEVICE_FAMILY = \(families.sorted().map(String.init).joined(separator: ","))). Set simulatorName to an iPad (e.g. 'iPad Pro 13-inch (M4)')."
                    ])
                }
                familySummary = "families \(families.sorted().map(String.init).joined(separator: ",")) match '\(entry.simulatorName)'"
            }
        }

        let schemePath = (projectFull as NSString).appendingPathComponent("xcshareddata/xcschemes/\(entry.scheme).xcscheme")
        var schemeSummary = ""
        if let xml = try? String(contentsOfFile: schemePath, encoding: .utf8) {
            schemeSummary = "\(countEnabledTestReferences(inSchemeXML: xml)) enabled test reference(s) in scheme '\(entry.scheme)'"
        }
        if try !hasTestsToRun(entry: entry, in: entry.repoPath) {
            let packages = ProjectReader.testedPackages(in: entry.repoPath)
            schemeSummary = packages.isEmpty ? "no tests in the project, so Shipyard skips them"
                : "the scheme has no tests, so Shipyard skips them. " + packageTestsNote(packages)
        }

        let parts = [familySummary, schemeSummary].filter { !$0.isEmpty }
        return parts.isEmpty ? "OK" : parts.joined(separator: "; ")
    }

    static func packageTestsNote(_ packages: [String]) -> String {
        let names = packages.map { $0 == "." ? "the repo’s own package" : $0 }.joined(separator: ", ")
        let first = packages.first ?? "."
        let command = first == "." ? "swift test" : "swift test --package-path \(first)"
        return "Tests that won’t run: \(names). To run them before each build, set testCommand, for example to: \(command)"
    }

    /// False when there is nothing to test. Throws when the project has tests that the scheme leaves out: a build must not
    /// go out looking tested because somebody forgot to tick a box.
    static func hasTestsToRun(entry: AppEntry, in root: String) throws -> Bool {
        let workspace = entry.workspace.flatMap { $0.isEmpty ? nil : $0 }
        switch ProjectReader.schemeTests(repo: root, project: entry.project, scheme: entry.scheme, workspace: workspace) {
        case .some: return true
        case .none: return false
        case .leftOut:
            throw NSError(domain: "Shipyard", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "The project has tests, but the \(entry.scheme) scheme runs none of them. In Xcode, choose Product → Scheme → Edit Scheme → Test, add them, and push the shared scheme. To ship without tests, set runTests to false."
            ])
        }
    }

    static func parseTargetedDeviceFamilies(_ pbx: String) -> Set<Int> {
        guard let regex = try? NSRegularExpression(pattern: #""?TARGETED_DEVICE_FAMILY"?\s*=\s*"?([0-9,\s]+)"?"#) else {
            return []
        }
        var families = Set<Int>()
        let ns = pbx as NSString
        let matches = regex.matches(in: pbx, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            guard match.numberOfRanges > 1 else { continue }
            let raw = ns.substring(with: match.range(at: 1))
            for token in raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
                if let n = Int(token) {
                    families.insert(n)
                }
            }
        }
        return families
    }

    static func countEnabledTestReferences(inSchemeXML xml: String) -> Int {
        if xml.contains("<TestPlanReference") {
            return 1
        }
        guard let regex = try? NSRegularExpression(pattern: #"<TestableReference\b([^>]*)>"#) else {
            return 0
        }
        let ns = xml as NSString
        let matches = regex.matches(in: xml, range: NSRange(location: 0, length: ns.length))
        var enabled = 0
        for match in matches {
            let attrs = match.numberOfRanges > 1 ? ns.substring(with: match.range(at: 1)) : ""
            if !attrs.contains(#"skipped = "YES""#) && !attrs.contains(#"skipped="YES""#) {
                enabled += 1
            }
        }
        return enabled
    }

    /// Copies git-ignored `*.local.xcconfig` files from the main repo into the worktree
    /// so `#include? "Signing.local.xcconfig"` resolves during archive/export.
    static func copyLocalXCConfigs(fromRepo repoPath: String, toWorktree worktree: String, xcconfigRel: String) -> [String] {
        let fm = FileManager.default
        let relDir: String
        if !xcconfigRel.isEmpty {
            relDir = (xcconfigRel as NSString).deletingLastPathComponent
        } else {
            relDir = ""
        }
        let srcDir = relDir.isEmpty ? repoPath : (repoPath as NSString).appendingPathComponent(relDir)
        let dstDir = relDir.isEmpty ? worktree : (worktree as NSString).appendingPathComponent(relDir)
        guard let names = try? fm.contentsOfDirectory(atPath: srcDir) else { return [] }
        var copied: [String] = []
        for name in names.sorted() where name.hasSuffix(".local.xcconfig") && !name.contains(".example.") {
            let src = (srcDir as NSString).appendingPathComponent(name)
            let dst = (dstDir as NSString).appendingPathComponent(name)
            try? fm.createDirectory(atPath: dstDir, withIntermediateDirectories: true)
            try? fm.removeItem(atPath: dst)
            if (try? fm.copyItem(atPath: src, toPath: dst)) != nil {
                copied.append(relDir.isEmpty ? name : "\(relDir)/\(name)")
            }
        }
        return copied
    }

    /// The same for a repo with no `xcconfig` in its release.json: every git-ignored `*.local.xcconfig`, wherever it is.
    static func copyIgnoredLocalXCConfigs(fromRepo repo: String, toWorktree worktree: String) -> [String] {
        let listed = (try? GitQueue.runGit(in: repo, [
            "-c", "core.quotePath=off", "ls-files", "-o", "-i", "--exclude-standard", "--", "*.local.xcconfig",
        ])) ?? ""
        let fm = FileManager.default
        return listed.split(separator: "\n").map(String.init).filter { path in
            // Build output and fetched packages are git-ignored too, and hold other people's configs.
            guard !path.contains(".example."), !path.split(separator: "/").dropLast().contains(where: {
                $0.hasPrefix(".") || $0.hasSuffix(".noindex") || ProjectReader.skipped.contains(String($0))
            }) else { return false }
            let target = (worktree as NSString).appendingPathComponent(path)
            guard !fm.fileExists(atPath: target) else { return false }
            try? fm.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            return (try? fm.copyItem(atPath: (repo as NSString).appendingPathComponent(path), toPath: target)) != nil
        }
    }

    static func parseDevelopmentTeam(_ text: String) -> String? {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") { continue }
            guard let regex = try? NSRegularExpression(pattern: #""?DEVELOPMENT_TEAM"?\s*=\s*"?([A-Z0-9]{10})"?"#) else { continue }
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            if let match = regex.firstMatch(in: trimmed, range: range),
               let r = Range(match.range(at: 1), in: trimmed) {
                return String(trimmed[r])
            }
        }
        return nil
    }

    static func resolveDevelopmentTeam(worktree: String, xcconfigRel: String, projectRel: String) -> String? {
        let fm = FileManager.default
        let relDir = xcconfigRel.isEmpty ? "" : (xcconfigRel as NSString).deletingLastPathComponent
        let configDir = relDir.isEmpty ? worktree : (worktree as NSString).appendingPathComponent(relDir)
        if let names = try? fm.contentsOfDirectory(atPath: configDir) {
            for name in names.sorted() where name.hasSuffix(".local.xcconfig") && !name.contains(".example.") {
                let full = (configDir as NSString).appendingPathComponent(name)
                if let text = try? String(contentsOfFile: full, encoding: .utf8),
                   let team = parseDevelopmentTeam(text) {
                    return team
                }
            }
        }
        if !xcconfigRel.isEmpty {
            let full = (worktree as NSString).appendingPathComponent(xcconfigRel)
            if let text = try? String(contentsOfFile: full, encoding: .utf8),
               let team = parseDevelopmentTeam(text) {
                return team
            }
        }
        let pbx = (worktree as NSString).appendingPathComponent("\(projectRel)/project.pbxproj")
        if let text = try? String(contentsOfFile: pbx, encoding: .utf8),
           let team = parseDevelopmentTeam(text) {
            return team
        }
        return nil
    }

    static func testCommand(
        entry: AppEntry,
        projectPath: String,
        derivedDataPath: String,
        gardenPath: String?
    ) -> (executable: String, args: [String], stepDetail: String) {
        // The project sits at `entry.project` inside the checkout; a workspace is named from the same root.
        let root = projectPath.hasSuffix(entry.project) ? String(projectPath.dropLast(entry.project.count)) : ""
        let container = entry.workspace?.isEmpty == false ? entry.containerArguments(in: root) : ["-project", projectPath]
        if let gardenPath {
            let isIPad = entry.simulatorName.localizedCaseInsensitiveContains("ipad")
            var args = [
                gardenPath, "run",
                "--project", entry.name,
                "--purpose", "Shipyard tests",
            ]
            if isIPad {
                args.append("--ipad")
            }
            args.append(contentsOf: [
                "--",
                "/usr/bin/xcodebuild", "test",
            ] + container + [
                "-scheme", entry.scheme,
                "-destination", "platform=iOS Simulator,id={udid}",
                "-derivedDataPath", derivedDataPath,
                "-retry-tests-on-failure", "-test-iterations", "2"
            ])
            let poolLabel = isIPad ? "xcode-garden iPad pool" : "xcode-garden pool"
            return ("/usr/bin/python3", args, "\(entry.scheme) via \(poolLabel) (retry=2)")
        } else {
            return (
                "/usr/bin/xcodebuild",
                [
                    "test",
                ] + container + [
                    "-scheme", entry.scheme,
                    "-destination", "platform=iOS Simulator,name=\(entry.simulatorName)",
                    "-derivedDataPath", derivedDataPath,
                    "-retry-tests-on-failure", "-test-iterations", "2"
                ],
                "\(entry.scheme) on \(entry.simulatorName) (retry=2)"
            )
        }
    }

    /// The repo's export options, or App Store ones with automatic signing when it has none.
    static func exportOptionsPath(entry: AppEntry, worktree: String, teamID: String?) throws -> String {
        guard entry.exportOptions.isEmpty else { return (worktree as NSString).appendingPathComponent(entry.exportOptions) }
        var options: [String: Any] = [
            "method": "app-store-connect", "destination": "upload", "signingStyle": "automatic", "uploadSymbols": true,
            // Shipyard has already chosen the number.
            "manageAppVersionAndBuildNumber": false,
        ]
        if let teamID { options["teamID"] = teamID }
        let folder = (worktree as NSString).appendingPathComponent(".shipyard")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = (folder as NSString).appendingPathComponent("ExportOptions-Generated.plist")
        try PropertyListSerialization.data(fromPropertyList: options, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
        return path
    }

    static func prepareExportOptionsPlist(origPath: String, worktree: String, teamID: String?, dryRun: Bool) throws -> String {
        var plist = try String(contentsOfFile: origPath, encoding: .utf8)
        if plist.contains("TEAM_ID") {
            guard let teamID, !teamID.isEmpty else {
                throw NSError(domain: "Shipyard", code: 12, userInfo: [
                    NSLocalizedDescriptionKey: "ExportOptions at \(origPath) contains TEAM_ID placeholder, but no DEVELOPMENT_TEAM was found in *.local.xcconfig or project.pbxproj."
                ])
            }
            plist = plist.replacingOccurrences(of: "TEAM_ID", with: teamID)
        }
        if dryRun {
            plist = plist.replacingOccurrences(
                of: #"<key>destination</key>\s*<string>upload</string>"#,
                with: "<key>destination</key>\n    <string>export</string>",
                options: .regularExpression
            )
        }
        let filename = dryRun ? "ExportOptions-DryRun.plist" : "ExportOptions-Resolved.plist"
        let outDir = (worktree as NSString).appendingPathComponent(".shipyard")
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let outPath = (outDir as NSString).appendingPathComponent(filename)
        try plist.write(toFile: outPath, atomically: true, encoding: .utf8)
        return outPath
    }

    /// Raises the build number where the repo keeps it, and returns the files it changed: the xcconfig if it has one,
    /// else the project spec and the project, so generating the project again keeps the number.
    static func raiseBuildNumber(in worktree: String, entry: AppEntry, to number: Int) throws -> [String] {
        func hasNumber(_ path: String) -> Bool {
            (try? String(contentsOfFile: (worktree as NSString).appendingPathComponent(path), encoding: .utf8))
                .flatMap(GitQueue.parseBuildNumber) != nil
        }
        let project = "\(entry.project)/project.pbxproj"
        let files = !entry.xcconfig.isEmpty && hasNumber(entry.xcconfig)
            ? [entry.xcconfig]
            : [entry.buildNumberFile, project].compactMap { $0 }.filter(hasNumber)
        guard !files.isEmpty else {
            throw NSError(domain: "Shipyard", code: 13, userInfo: [
                NSLocalizedDescriptionKey: "No CURRENT_PROJECT_VERSION in \(entry.xcconfig.isEmpty ? project : entry.xcconfig). Set Current Project Version in the target’s build settings."
            ])
        }
        for file in files { try bumpBuildNumber(at: (worktree as NSString).appendingPathComponent(file), to: number) }
        return files
    }

    private static func bumpBuildNumber(at filePath: String, to buildNumber: Int) throws {
        let orig = try String(contentsOfFile: filePath, encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"("?CURRENT_PROJECT_VERSION"?\s*[=:]\s*["']?)[0-9]+(["']?)"#)
        let range = NSRange(orig.startIndex..., in: orig)
        let bumped = regex.stringByReplacingMatches(in: orig, range: range, withTemplate: "$1\(buildNumber)$2")
        try bumped.write(toFile: filePath, atomically: true, encoding: .utf8)
    }

    private static func commitIfChanged(in worktree: String, paths: [String], message: String, log: (String) -> Void) throws {
        let changed = try paths.filter { try !GitQueue.runGit(in: worktree, ["status", "--porcelain", "--", $0]).isEmpty }
        guard !changed.isEmpty else { return }
        _ = try GitQueue.runGit(in: worktree, ["commit", "-q", "-m", message, "--"] + changed)
        log("Committed: \(message)")
    }

    /// Runs one step's command and logs its output. `failureDetail` explains a nonzero exit better than the output can;
    /// when it returns nil, the most useful line of the output does.
    static func runProcess(
        _ exe: String,
        args: [String],
        cwd: String,
        displayCommand: String? = nil,
        environment: [String: String] = [:],
        failureDetail: () -> String? = { nil },
        activeRun: ActiveRun,
        observer: ReleaseObserver,
        onLine: (String) -> Void
    ) async throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)

        // Ensure GUI .app processes still have Homebrew / standard binaries on PATH.
        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let required = ["/opt/homebrew/bin", "/usr/local/bin"]
        let missing = required.filter { !existingPath.split(separator: ":").contains(Substring($0)) }
        if !missing.isEmpty {
            env["PATH"] = (missing + [existingPath]).joined(separator: ":")
        }
        proc.environment = env.merging(environment) { $1 }

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        observer.onProcess(proc)
        defer { observer.onProcess(nil) }

        // Set before the process starts. `waitUntilExit` needs its thread's run loop to hear of the exit, and after an
        // `await` this may be another thread, where it once waited forever for a command that had ended.
        let (exit, exited) = AsyncStream.makeStream(of: Never.self)
        proc.terminationHandler = { _ in exited.finish() }

        activeRun.log("$ \((exe as NSString).lastPathComponent) \(args.joined(separator: " "))")
        try Task.checkCancellation()
        try proc.run()

        var diagnostics = BuildDiagnostics()
        do {
            try await withTaskCancellationHandler {
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    try Task.checkCancellation()
                    activeRun.log(line)
                    diagnostics.read(line)
                    onLine(line)
                }
            } onCancel: {
                if proc.isRunning {
                    proc.terminate()
                }
            }
        } catch {
            if proc.isRunning { proc.terminate() }
            // A cancellation from the async pipe must also wait for Xcode to exit.
            await Task.detached { for await _ in exit {} }.value
            throw error
        }
        // In a task of its own, so a cancelled run still waits for the command to stop.
        await Task.detached { for await _ in exit {} }.value
        try Task.checkCancellation()

        if proc.terminationStatus != 0 {
            throw ProcessError.exited(
                command: displayCommand ?? (exe as NSString).lastPathComponent,
                status: proc.terminationStatus,
                detail: failureDetail() ?? diagnostics.detail
            )
        }
    }
}
