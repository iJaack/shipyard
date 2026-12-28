import Foundation
import Testing
@testable import ShipyardCore

private struct ReleaseOrigin {
    let source: TestRepo
    let checkout: TestRepo
    let bare: TestRepo
    let entry: AppEntry

    init(mode: ReleaseCoordination = .branch, afterShip: AfterShip? = nil) throws {
        source = try TestRepo()
        checkout = try TestRepo()
        bare = try TestRepo()
        try bare.git(["init", "-q", "--bare", "origin.git"])
        let remote = bare.path + "/origin.git"
        var config = source.entry
        config.coordinateReleases = mode
        config.afterShip = afterShip
        config.repoPath = "."
        let manifest = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        try source.write("release.json", manifest)
        try source.write("apple/Sample.xcodeproj/project.pbxproj", "CURRENT_PROJECT_VERSION = 4;")
        try source.write("apple/Build.xcconfig", "CURRENT_PROJECT_VERSION = 4\nMARKETING_VERSION = 1.0\n")
        try source.write("e.plist", "")
        try source.commit("Add sample app")
        for repo in [source, checkout] {
            try repo.git(["remote", "add", "origin", remote])
        }
        try source.git(["push", "-q", "origin", "main"])
        try checkout.git(["fetch", "-q", "origin", "main"])
        try checkout.git(["reset", "-q", "--hard", "origin/main"])
        config.repoPath = source.path
        entry = config
    }

    var peer: AppEntry {
        var peer = entry
        peer.repoPath = checkout.path
        return peer
    }

    func remove() {
        source.remove()
        checkout.remove()
        bare.remove()
    }

    func hook(_ script: String, named name: String = "pre-receive") throws {
        let path = "origin.git/hooks/\(name)"
        try bare.write(path, "#!/bin/sh\n" + script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bare.path + "/" + path)
    }

    func remoteRef(_ ref: String) throws -> String {
        try source.git(["ls-remote", "--refs", "origin", ref])
    }
}

@Test(arguments: [ReleaseCoordination.branch, .tag])
func coordinatedReleaseWaitsAcrossCheckoutsAndIgnoresOtherAppIDs(mode: ReleaseCoordination) async throws {
    let fixture = try ReleaseOrigin(mode: mode)
    defer { fixture.remove() }

    let owner = try await RemoteReleaseLock.acquire(for: fixture.entry)
    let namespace = mode == .tag ? "tags" : "heads"
    #expect(owner.ref == "refs/\(namespace)/shipyard/release-lock/1")
    #expect(try fixture.remoteRef(owner.ref) == "\(owner.tip)\t\(owner.ref)")
    #expect(try fixture.source.git(["ls-tree", owner.tip]).isEmpty)
    #expect(try fixture.source.git(["rev-list", "--count", owner.tip]) == "1")

    var otherApp = fixture.peer
    otherApp.asc.appId = "2"
    let independent = try await RemoteReleaseLock.acquire(for: otherApp)
    #expect(independent.ref != owner.ref)
    try await independent.release()

    let waiting = CollectedLines()
    let contender = Task {
        try await RemoteReleaseLock.acquire(for: fixture.peer, wait: .seconds(15), poll: .milliseconds(50)) {
            waiting.append($0)
        }
    }
    let deadline = ContinuousClock().now + .seconds(10)
    while waiting.all.isEmpty, ContinuousClock().now < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(waiting.all.count == 1)
    try await owner.release()
    let next = try await contender.value
    #expect(next.waited)
    #expect(next.tip != owner.tip)
    await #expect(throws: RemoteReleaseLock.Failure.self) { try await owner.release() }
    await #expect(throws: RemoteReleaseLock.Failure.self) { try await owner.verifyOwnership() }
    try await next.verifyOwnership()
    try await next.release()
    #expect(try fixture.remoteRef(next.ref).isEmpty)
}

@Test func simultaneousCreateRaceWaitsForWinningOwner() async throws {
    let fixture = try ReleaseOrigin()
    defer { fixture.remove() }
    // Both receive-pack processes enter this hook before either can update the ref.
    try fixture.hook("""
        read old new ref
        case "$old" in *[!0]*) exit 0;; esac
        mkdir -p race
        mkdir "race/$$"
        for attempt in 1 2 3 4 5 6 7 8 9 10; do
            set -- race/*
            if [ "$#" -ge 2 ]; then exit 0; fi
            sleep 0.1
        done
        exit 1
        """)
    let waiting = CollectedLines()
    let completed = CollectedLines()
    let first = Task {
        let lock = try await RemoteReleaseLock.acquire(for: fixture.entry, wait: .seconds(12), poll: .milliseconds(50)) {
            waiting.append($0)
        }
        completed.append(lock.tip)
        return lock
    }
    let second = Task {
        let lock = try await RemoteReleaseLock.acquire(for: fixture.peer, wait: .seconds(12), poll: .milliseconds(50)) {
            waiting.append($0)
        }
        completed.append(lock.tip)
        return lock
    }
    let deadline = ContinuousClock().now + .seconds(8)
    while (completed.all.isEmpty || waiting.all.isEmpty), ContinuousClock().now < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    let winner = try #require(completed.all.first)
    #expect(completed.all.count == 1)
    #expect(waiting.all.count == 1)
    try fixture.source.git(["push", "-q", "--force-with-lease=refs/heads/shipyard/release-lock/1:\(winner)",
                            "origin", ":refs/heads/shipyard/release-lock/1"])
    let owners = try await [first.value, second.value]
    let next = try #require(owners.first(where: { $0.waited }))
    try await next.release()
    #expect(try fixture.remoteRef(next.ref).isEmpty)
}

@Test func coordinatedReleaseFailsClosedOnTimeoutCancellationAndDeniedPush() async throws {
    let fixture = try ReleaseOrigin()
    defer { fixture.remove() }
    let owner = try await RemoteReleaseLock.acquire(for: fixture.entry)
    await #expect(throws: RemoteReleaseLock.Failure.self) {
        try await RemoteReleaseLock.acquire(for: fixture.peer, wait: .seconds(1), poll: .milliseconds(50))
    }
    let waiter = Task { try await RemoteReleaseLock.acquire(for: fixture.peer) }
    try await Task.sleep(for: .milliseconds(400))
    waiter.cancel()
    await #expect(throws: CancellationError.self) { try await waiter.value }
    try await owner.verifyOwnership()
    try await owner.release()

    try fixture.hook("exit 1\n")
    await #expect(throws: RemoteReleaseLock.Failure.self) {
        try await RemoteReleaseLock.acquire(for: fixture.entry)
    }
    #expect(try fixture.remoteRef(owner.ref).isEmpty)
}

@Test func cancellingAfterRemoteLockCreationReleasesTheLock() async throws {
    let fixture = try ReleaseOrigin()
    defer { fixture.remove() }
    // Hold the create push after receive-pack updates the ref but before Git returns.
    try fixture.hook("""
        read old new ref
        case "$old" in *[!0]*) exit 0;; esac
        touch created
        for attempt in $(seq 1 200); do
            test -f resume && exit 0
            sleep 0.05
        done
        """, named: "post-receive")
    let ref = "refs/heads/shipyard/release-lock/1"
    let acquisition = Task { try await RemoteReleaseLock.acquire(for: fixture.entry) }
    let marker = fixture.bare.path + "/origin.git/created"
    let deadline = ContinuousClock().now + .seconds(10)
    while !FileManager.default.fileExists(atPath: marker), ContinuousClock().now < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(FileManager.default.fileExists(atPath: marker))
    #expect(try !fixture.remoteRef(ref).isEmpty)
    acquisition.cancel()
    try fixture.bare.write("origin.git/resume", "")
    await #expect(throws: CancellationError.self) { try await acquisition.value }
    #expect(try fixture.remoteRef(ref).isEmpty)
}

@Test func coordinatedShipRetryAndResumeFailBeforePlanningWhenOriginDeniesOwnership() async throws {
    let fixture = try ReleaseOrigin()
    defer { fixture.remove() }
    try fixture.hook("exit 1\n")
    let base = URL(fileURLWithPath: fixture.bare.path + "/runs")
    let plans = CollectedLines()
    let observer = ReleaseObserver(onPlan: { _ in plans.append("planned") })

    for (mode, retry, build): (RunMode, Bool, Int?) in [(.ship, false, nil), (.ship, true, nil), (.resume, false, 4)] {
        let options = ReleaseOptions(resumeBuildNumber: build, retryFailedRun: retry, runStoreBase: base)
        await #expect(throws: RemoteReleaseLock.Failure.self) {
            try await ReleaseEngine.execute(entry: fixture.entry, mode: mode, options: options, observer: observer)
        }
        let run = try #require(RunStore.loadLatest(appName: fixture.entry.name, base: base))
        #expect(run.failedStep == .preflight)
        #expect(run.completedSteps.isEmpty)
    }
    #expect(plans.all.isEmpty)
}

@Test func coordinatedReleaseRejectsStaleManifestAndRecognizesRemoteBuildEvidence() async throws {
    let fixture = try ReleaseOrigin()
    defer { fixture.remove() }
    let repo = fixture.source
    let entry = fixture.entry
    var stale = entry
    stale.coordinateReleases = nil
    let initial = try GitQueue.releaseRevision(for: entry)
    #expect(throws: RemoteReleaseLock.Failure.self) { try ReleaseEngine.coordinatedEntry(local: stale, at: initial) }
    stale = entry
    stale.asc.appId = "2"
    #expect(throws: RemoteReleaseLock.Failure.self) { try ReleaseEngine.coordinatedEntry(local: stale, at: initial) }

    let lock = try await RemoteReleaseLock.acquire(for: entry)
    var snap = try GitQueue.releaseSnapshot(for: entry, runStoreBase: URL(fileURLWithPath: fixture.bare.path))
    let fresh = ReleasePlan(buildNumber: 6, version: snap.version)
    #expect(try await ReleaseEngine.publishedBuild(for: entry, snapshot: snap, lock: lock, plan: fresh) == nil)

    try repo.write("apple/Build.xcconfig", "CURRENT_PROJECT_VERSION = 5\nMARKETING_VERSION = 1.0\n")
    try repo.commit(GitQueue.uploadMessage(build: 5, archive: initial, previousBase: ""))
    try repo.git(["push", "-q", "origin", "main"])
    snap = try GitQueue.releaseSnapshot(for: entry, runStoreBase: URL(fileURLWithPath: fixture.bare.path))
    #expect(try await ReleaseEngine.publishedBuild(for: entry, snapshot: snap, lock: lock, plan: fresh) == 5)

    // A previous owner released the lock without publishing the upload we need to finish.
    var previous = RunRecord(
        id: "timeout", appName: entry.name, repoPath: entry.repoPath, mode: .ship, status: .failed,
        source: "cli", buildNumber: 6, version: snap.version, commit: initial,
        completedSteps: [.tests, .archive, .upload], failedStep: .distribute, logPath: ""
    )
    for explicitRetry in [true, false] {
        // A normal ship also resumes an unfinished upload when the branch hasn't moved.
        if !explicitRetry { previous.commit = snap.commit }
        let plan = try ReleaseEngine.plan(
            mode: .ship, options: ReleaseOptions(retryFailedRun: explicitRetry), snapshot: snap, ascLatest: 6,
            isAscLatestRejected: false, previous: previous, archiveExists: false
        )
        #expect(plan.buildNumber == 6)
        #expect(plan.firstPhase == .processing)
        #expect(try await ReleaseEngine.publishedBuild(for: entry, snapshot: snap, lock: lock, plan: plan) == nil)
    }
    for target in [5, 6] {
        let resume = try ReleaseEngine.plan(
            mode: .resume, options: ReleaseOptions(resumeBuildNumber: target), snapshot: snap, ascLatest: 6,
            isAscLatestRejected: false, previous: previous, archiveExists: false
        )
        let candidate = try await ReleaseEngine.publishedBuild(for: entry, snapshot: snap, lock: lock, plan: resume)
        #expect(candidate == (target == 5 ? 5 : nil))
    }

    try repo.write("apple/App.swift", "let release = 6\n")
    let newer = try repo.commit("New unshipped app code")
    try repo.git(["push", "-q", "origin", "main"])
    snap = try GitQueue.releaseSnapshot(for: entry, runStoreBase: URL(fileURLWithPath: fixture.bare.path))
    #expect(try await ReleaseEngine.publishedBuild(for: entry, snapshot: snap, lock: lock, plan: fresh) == nil)

    try repo.git(["tag", "testflight/6", newer])
    #expect(try await lock.publishedTag(build: 6, at: newer) == false)
    try repo.git(["push", "-q", "origin", "refs/tags/testflight/6"])
    #expect(try await lock.publishedTag(build: 6, at: newer))
    #expect(try await lock.publishedTag(build: 6, at: initial) == false)
    try await lock.release()
}

@Test func publishedTestFlightTagDoesNotSkipPendingPullRequestPush() async throws {
    let fixture = try ReleaseOrigin(afterShip: .pullRequest)
    defer { fixture.remove() }
    let entry = fixture.peer
    let source = try GitQueue.releaseRevision(for: fixture.entry)
    let build = 5
    try ReleaseEngine.pushTag(build: build, at: source, from: fixture.source.path)
    #expect(try fixture.remoteRef("refs/heads/shipyard/build-\(build)").isEmpty)

    let lock = try await RemoteReleaseLock.acquire(for: entry)
    let snap = try GitQueue.releaseSnapshot(for: entry, runStoreBase: URL(fileURLWithPath: fixture.bare.path))
    #expect(snap.lastBuild == build)
    #expect(snap.queueBase == snap.sourceCommit)
    let fresh = try ReleaseEngine.plan(
        mode: .ship, options: ReleaseOptions(), snapshot: snap, ascLatest: build,
        isAscLatestRejected: false, previous: nil, archiveExists: false
    )
    #expect(try await ReleaseEngine.publishedBuild(for: entry, snapshot: snap, lock: lock, plan: fresh) == build)

    let previous = RunRecord(
        id: "push-failed", appName: entry.name, repoPath: entry.repoPath, mode: .ship, status: .failed,
        source: "cli", buildNumber: build, version: snap.version, commit: snap.commit,
        completedSteps: [.tests, .archive, .upload, .distribute, .hooks], failedStep: .push, logPath: ""
    )
    let retry = try ReleaseEngine.plan(
        mode: .ship, options: ReleaseOptions(retryFailedRun: true), snapshot: snap, ascLatest: build,
        isAscLatestRejected: false, previous: previous, archiveExists: false
    )
    let resume = try ReleaseEngine.plan(
        mode: .resume, options: ReleaseOptions(resumeBuildNumber: build), snapshot: snap, ascLatest: build,
        isAscLatestRejected: false, previous: previous, archiveExists: false
    )
    var tagOnly = entry
    tagOnly.afterShip = .tag
    for continuation in [retry, resume] {
        #expect(continuation.buildNumber == build)
        #expect(continuation.skipped.contains(.upload))
        #expect(!continuation.skipped.contains(.push))
        #expect(try await ReleaseEngine.publishedBuild(for: entry, snapshot: snap, lock: lock, plan: continuation) == nil)
        #expect(try await ReleaseEngine.publishedBuild(for: tagOnly, snapshot: snap, lock: lock, plan: continuation) == build)
    }
    try await lock.release()
}

@Test(arguments: [false, true])
func publishedBuildBumpRecognizesUnicodePathsAndRejectsUnrelatedChanges(relativeDots: Bool) throws {
    let repo = try TestRepo()
    defer { repo.remove() }
    try repo.git(["config", "--local", "core.quotePath", "true"])
    var app = repo.entry
    app.project = "apple/東京.xcodeproj"
    let projectFile = app.project + "/project.pbxproj"
    let latest = "公開/latest.json"
    let config = "apple/Build.xcconfig"
    let spec = "apple/project.yml"
    app.xcconfig = relativeDots ? "apple/./Build.xcconfig" : config
    app.buildNumberFile = relativeDots ? "apple/./project.yml" : spec
    if relativeDots { app.project = "apple//東京.xcodeproj" }
    app.hooks = HooksConfig(latestJsonPath: relativeDots ? "./公開/./latest.json" : latest)
    try repo.write(projectFile, "CURRENT_PROJECT_VERSION = 4;")
    let base = try repo.commit("Add sample app")

    func isPublished() throws -> Bool {
        let snapshot = try GitQueue.snapshot(for: app, at: "HEAD", runStoreBase: URL(fileURLWithPath: repo.path))
        #expect(snapshot.lastBuild == 5)
        #expect(snapshot.queueBase == base)
        return try ReleaseEngine.hasPublishedBuildBump(for: app, snapshot: snapshot)
    }

    try repo.write(projectFile, "CURRENT_PROJECT_VERSION = 5;")
    try repo.write(config, "CURRENT_PROJECT_VERSION = 5")
    try repo.write(spec, "CURRENT_PROJECT_VERSION: 5")
    try repo.commit(GitQueue.uploadMessage(build: 5, archive: base, previousBase: ""))
    #expect(try isPublished())

    try repo.write(latest, #"{"build":5}"#)
    try repo.commit("Offer TestFlight build 5")
    #expect(try isPublished())

    try repo.write("apple/App.swift", "let release = 6\n")
    try repo.git(["add", "apple/App.swift"])
    try repo.git(["commit", "-q", "--amend", "--no-edit"])
    #expect(try !isPublished())
}

@Test func coordinatedReleaseCleansUpIfPushedSettingsChangeDuringAcquisition() async throws {
    let fixture = try ReleaseOrigin()
    defer { fixture.remove() }
    let repo = fixture.source
    var stale = fixture.entry
    stale.repoPath = "."
    stale.coordinateReleases = .disabled
    try repo.write("release.json", String(decoding: try JSONEncoder().encode(stale), as: UTF8.self))
    let changed = try repo.commit("Disable coordination while the contender is acquiring")
    try repo.git(["push", "-q", "origin", "HEAD:refs/heads/changed-config"])

    let hook = "origin.git/hooks/post-receive"
    try fixture.bare.write(hook, """
        #!/bin/sh
        read old new ref
        case "$ref:$new" in
            refs/heads/shipyard/release-lock/1:*)
                case "$new" in
                    *[!0]*) git update-ref refs/heads/main \(changed) ;;
                esac
                ;;
        esac
        """)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.bare.path + "/" + hook)
    let base = URL(fileURLWithPath: fixture.bare.path + "/runs")
    let logs = CollectedLines()
    let observer = ReleaseObserver(onLog: { logs.append($0) })
    await #expect(throws: RemoteReleaseLock.Failure.self) {
        try await ReleaseEngine.execute(entry: fixture.entry, mode: .ship, options: ReleaseOptions(runStoreBase: base),
                                        observer: observer)
    }
    #expect(logs.all.contains { $0.hasPrefix("Acquired refs/heads/shipyard/release-lock/1") })
    #expect(logs.all.contains("Released refs/heads/shipyard/release-lock/1."))
    #expect(try fixture.remoteRef("refs/heads/shipyard/release-lock/1").isEmpty)
    let run = try #require(RunStore.loadLatest(appName: fixture.entry.name, base: base))
    #expect(run.failedStep == .preflight)
    #expect(run.error?.contains("Local and pushed release coordination settings differ") == true)
}

@Test func tagModeRequiresMatchingManifestAndRejectsLegacyReaders() throws {
    let fixture = try ReleaseOrigin(mode: .tag)
    defer { fixture.remove() }
    let entry = fixture.entry
    #expect(try ReleaseEngine.coordinatedEntry(local: entry, at: "HEAD")?.coordinateReleases == .tag)
    var stale = entry
    stale.coordinateReleases = .branch
    #expect(throws: RemoteReleaseLock.Failure.self) { try ReleaseEngine.coordinatedEntry(local: stale, at: "HEAD") }
    struct Legacy: Decodable { let coordinateReleases: Bool? }
    let manifest = try JSONEncoder().encode(entry)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(Legacy.self, from: manifest) }
    for value in ["true", "false", "\"tag\""] {
        let data = Data(value.utf8)
        let mode = try JSONDecoder().decode(ReleaseCoordination.self, from: data)
        #expect(try JSONEncoder().encode(mode) == data)
    }
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(ReleaseCoordination.self, from: Data("\"typo\"".utf8)) }
}
