import Darwin
import Foundation

/// A temporary ref on the app's origin. The owner commit is unique to this
/// acquisition, so a delayed cleanup cannot delete a later owner's ref.
struct RemoteReleaseLock: Sendable {
    struct Failure: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    let ref: String
    let tip: String
    let waited: Bool
    private let repo: String
    private let origin: String

    static func acquire(
        for entry: AppEntry,
        wait: Duration = .seconds(30 * 60),
        poll: Duration = .seconds(5),
        onWait: (String) -> Void = { _ in }
    ) async throws -> Self {
        let appId = entry.asc.appId
        guard appId.utf8.first.map({ (49...57).contains($0) }) == true,
              appId.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw Failure("Release coordination requires a numeric App Store Connect app ID.")
        }
        let repo = entry.repoPath
        let namespace = entry.coordinateReleases == .tag ? "tags" : "heads"
        let ref = "refs/\(namespace)/shipyard/release-lock/\(appId)"
        let clock = ContinuousClock()
        let deadline = clock.now + wait
        let origin = try await singleOrigin(in: repo, until: deadline)
        let tree = try await checkedGit(in: repo, ["hash-object", "-w", "-t", "tree", "--stdin"], until: deadline)
        let tip = try await checkedGit(in: repo, [
            "-c", "user.name=Shipyard", "-c", "user.email=shipyard@localhost", "-c", "commit.gpgSign=false",
            "commit-tree", tree, "-m", "Shipyard release lock \(UUID().uuidString)",
        ], until: deadline)

        var waited = false
        while clock.now < deadline {
            try Task.checkCancellation()
            let current = try await remoteTip(in: repo, ref: ref, until: deadline)
            if current.isEmpty {
                // Refuse to use different origin endpoints between the lookup and lease.
                guard try await singleOrigin(in: repo, until: deadline) == origin else {
                    throw Failure("Origin changed while waiting for the release lock. Check the repository before shipping.")
                }
                try Task.checkCancellation()
                let result: GitResult
                do {
                    // The remote can accept the ref before Git exits. Let the bounded
                    // push settle so cancellation cannot strand an unclaimed lock.
                    result = try await Task.detached {
                        try await git(in: repo, pushArguments(ref: ref, expected: "", update: tip), until: deadline)
                    }.value
                } catch {
                    onWait("Could not confirm creation of release lock \(ref) at \(tip). Check origin before shipping.")
                    throw error
                }
                if result.status == 0 {
                    let lock = Self(ref: ref, tip: tip, waited: waited, repo: repo, origin: origin)
                    if Task.isCancelled {
                        do {
                            try await Task.detached { try await lock.release() }.value
                        } catch {
                            throw Failure("Could not confirm release lock cleanup after cancellation. Check \(ref) at \(tip) on origin. \(error.localizedDescription)")
                        }
                        throw CancellationError()
                    }
                    return lock
                }
                let statuses = result.output.split(separator: "\n")
                let rejection = "!\t\(tip):\(ref)\t"
                let stale = statuses.contains(Substring(rejection + "[rejected] (stale info)"))
                // Both pushes can see an absent ref before the receiving server
                // processes them. Confirm the conflicting tip if it reports that race.
                let rejectedUpdate = ["failed to update ref", "reference already exists"].contains {
                    statuses.contains(Substring(rejection + "[remote rejected] (\($0))"))
                }
                let conflict = rejectedUpdate
                    ? try await remoteTip(in: repo, ref: ref, until: deadline)
                    : ""
                guard stale || (!conflict.isEmpty && conflict != tip) else {
                    throw Failure("Could not confirm creation of release lock \(ref) at \(tip). Check origin write access and the remote ref before shipping.")
                }
            }

            if !waited {
                onWait("Waiting for another Shipyard release to finish (\(ref))…")
                waited = true
            }
            try await clock.sleep(until: min(deadline, clock.now + poll))
        }
        throw Failure("Timed out waiting for release lock \(ref). Check whether the other release is still running.")
    }

    func verifyOrigin() async throws {
        guard try await Self.singleOrigin(in: repo, until: ContinuousClock().now + .seconds(30)) == origin else {
            throw Failure("Origin changed after acquiring the release lock. Restore it and inspect \(ref) at \(tip).")
        }
    }

    func verifyOwnership() async throws {
        try await verifyOrigin()
        guard try await Self.remoteTip(in: repo, ref: ref, until: ContinuousClock().now + .seconds(30)) == tip else {
            throw Failure("Release lock \(ref) no longer points to \(tip). Check origin before continuing the release.")
        }
    }

    func publishedTag(build: Int, at commit: String) async throws -> Bool {
        let tag = "refs/tags/testflight/\(build)"
        let result = try await Self.checkedGit(in: repo, ["ls-remote", "origin", tag, tag + "^{}"],
                                               until: ContinuousClock().now + .seconds(30))
        let lines = result.split(separator: "\n")
        let peeled = lines.first { $0.hasSuffix("\t" + tag + "^{}") }
        let raw = lines.first { $0.hasSuffix("\t" + tag) }
        return (peeled ?? raw)?.split(separator: "\t").first == Substring(commit)
    }

    func release() async throws {
        let deadline = ContinuousClock().now + .seconds(30)
        guard try await Self.singleOrigin(in: repo, until: deadline) == origin else {
            throw Failure("Origin changed. Check the original remote for \(ref) at \(tip).")
        }
        let result = try await Self.git(in: repo, Self.pushArguments(ref: ref, expected: tip, update: ""), until: deadline)
        guard result.status == 0 else {
            throw Failure("Git rejected or could not confirm deleting the lock. Check \(ref) at \(tip) on origin.")
        }
    }

    private static func pushArguments(ref: String, expected: String, update: String) -> [String] {
        ["push", "--porcelain", "--no-follow-tags", "--recurse-submodules=no", "--force-with-lease=\(ref):\(expected)",
         "origin", "\(update):\(ref)"]
    }

    private static func remoteTip(in repo: String, ref: String, until deadline: ContinuousClock.Instant) async throws -> String {
        let result = try await checkedGit(in: repo, ["ls-remote", "--refs", "origin", ref], until: deadline)
        if result.isEmpty { return "" }
        let fields = result.split(separator: "\t")
        guard fields.count == 2, fields[1] == Substring(ref),
              [40, 64].contains(fields[0].count), fields[0].allSatisfy(\.isHexDigit) else {
            throw Failure("Origin returned an unexpected release lock ref.")
        }
        return String(fields[0])
    }

    private static func singleOrigin(in repo: String, until deadline: ContinuousClock.Instant) async throws -> String {
        let fetch = try await checkedGit(in: repo, ["remote", "get-url", "--all", "origin"], until: deadline)
        let push = try await checkedGit(in: repo, ["remote", "get-url", "--push", "--all", "origin"], until: deadline)
        guard !fetch.isEmpty, !fetch.contains("\n"), fetch == push else {
            throw Failure("Release coordination requires origin to have one URL for both fetch and push.")
        }
        return fetch
    }

    private struct GitResult {
        let status: Int32
        let output: String
    }

    private static func checkedGit(in repo: String, _ args: [String], until deadline: ContinuousClock.Instant) async throws -> String {
        let result = try await git(in: repo, args, until: deadline)
        guard result.status == 0 else {
            throw Failure("Git \(args[0]) failed while checking release coordination on origin.")
        }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func git(in repo: String, _ args: [String], until deadline: ContinuousClock.Instant) async throws -> GitResult {
        try Task.checkCancellation()
        let clock = ContinuousClock()
        let commandDeadline = min(deadline, clock.now + .seconds(30))
        guard clock.now < commandDeadline else {
            throw Failure("Release coordination reached its Git time limit.")
        }

        // Capture Git porcelain separately from transport diagnostics and avoid pipe
        // backpressure. Transport diagnostics can contain the configured origin URL.
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("shipyard-lock-\(UUID().uuidString)")
        try Data().write(to: output, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repo] + args
        process.environment = ProcessInfo.processInfo.environment.merging([
            "GIT_TERMINAL_PROMPT": "0", "GIT_EDITOR": ":", "LC_ALL": "C",
        ]) { _, value in value }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            while process.isRunning {
                guard clock.now < commandDeadline else {
                    throw Failure("Git \(args[0]) timed out during release coordination. Check origin before shipping.")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw error
        }
        return GitResult(status: process.terminationStatus, output: String(decoding: try Data(contentsOf: output), as: UTF8.self))
    }
}
