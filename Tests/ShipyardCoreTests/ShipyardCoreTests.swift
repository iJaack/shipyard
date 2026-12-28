import CryptoKit
import Foundation
import Testing
@testable import ShipyardCore

@Test func parsesBuildNumberAndMarketingVersion() {
    let xcconfig = """
    // TestFlight settings
    MARKETING_VERSION = 0.4.0
    CURRENT_PROJECT_VERSION = 53
    """
    #expect(GitQueue.parseBuildNumber(xcconfig) == 53)
    #expect(GitQueue.parseMarketingVersion(xcconfig) == "0.4.0")
}

@Test func buildsAutoThemeFromChanges() {
    let changes = [
        QueuedChange(id: "1", kind: .big, title: "Links show a big picture"),
        QueuedChange(id: "2", kind: .new, title: "Feed pictures show a colour preview"),
    ]
    #expect(GitQueue.autoTheme(changes: changes, internalCommits: 0) == "Links show a big picture, and feed pictures show a colour preview.")
    let long = ["First " + String(repeating: "a", count: 80), "Second " + String(repeating: "b", count: 80)]
        .map { QueuedChange(id: $0, kind: .new, title: $0) }
    #expect(GitQueue.autoTheme(changes: long, internalCommits: 0) == long[0].title + ".")
    #expect(GitQueue.autoTheme(changes: [], internalCommits: 3) == "Performance improvements and bug fixes.")
}

@Test func signsValidES256JWT() throws {
    let key = P256.Signing.PrivateKey()
    let client = try AppStoreConnectClient(appId: "123", issuerId: "issuer-1", keyId: "KEY123", pemKey: key.pemRepresentation)
    let jwt = try client.makeJWT(now: Date(timeIntervalSince1970: 1_800_000_000))
    let parts = jwt.split(separator: ".")
    #expect(parts.count == 3)
}

@Test func resolvesV1URLsCorrectly() throws {
    let key = P256.Signing.PrivateKey()
    let defaultClient = try AppStoreConnectClient(appId: "123", issuerId: "iss", keyId: "KID", pemKey: key.pemRepresentation)
    #expect(try defaultClient.resolveURL(for: "apps/123/betaGroups?limit=200").absoluteString
        == "https://api.appstoreconnect.apple.com/v1/apps/123/betaGroups?limit=200")
    #expect(try defaultClient.resolveURL(for: "/builds?filter[app]=123&limit=1").absoluteString
        == "https://api.appstoreconnect.apple.com/v1/builds?filter%5Bapp%5D=123&limit=1")

    // Even if a caller passes a baseURL without a trailing slash, /v1/ must be preserved.
    let noSlashBase = URL(string: "https://example.test/v1")!
    let customClient = try AppStoreConnectClient(appId: "123", issuerId: "iss", keyId: "KID", pemKey: key.pemRepresentation, baseURL: noSlashBase)
    #expect(try customClient.resolveURL(for: "apps/123/betaGroups").absoluteString
        == "https://example.test/v1/apps/123/betaGroups")
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func makeStubSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { self.storage = value }
    func withValue<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
    var value: T { withValue { $0 } }
}

@Suite(.serialized)
struct StubbedASCClientTests {
@Test func distributeAndWaitForApprovalHitsV1EndpointsInOrder() async throws {
    let key = P256.Signing.PrivateKey()
    let session = makeStubSession()
    let recorded = Box<[String]>([])
    let pollCount = Box<Int>(0)

    StubURLProtocol.handler = { req in
        let method = req.httpMethod ?? "GET"
        let url = req.url!.absoluteString
        recorded.withValue { $0.append("\(method) \(url)") }
        #expect(url.hasPrefix("https://api.appstoreconnect.apple.com/v1/"))
        #expect((req.value(forHTTPHeaderField: "Authorization") ?? "").hasPrefix("Bearer "))

        if method == "GET" && url.contains("/v1/apps/6831841633/betaGroups") {
            let body = #"{"data":[{"id":"grp-1","type":"betaGroups","attributes":{"name":"Friends","isInternalGroup":false}}]}"#
            return (200, Data(body.utf8))
        }
        if method == "GET" && url.contains("/v1/builds?filter%5Bapp%5D=6831841633") {
            let body = #"{"data":[{"id":"bld-55","type":"builds","attributes":{"version":"55","processingState":"VALID"}}],"included":[{"id":"det-55","type":"buildBetaDetails","attributes":{"externalBuildState":"READY_FOR_BETA_SUBMISSION"}}]}"#
            return (200, Data(body.utf8))
        }
        if method == "GET" && url.hasSuffix("/v1/builds/bld-55/betaBuildLocalizations") {
            return (200, Data(#"{"data":[]}"#.utf8))
        }
        if method == "GET" && url.contains("/v1/apps/6831841633?fields%5Bapps%5D=primaryLocale") {
            return (200, Data(#"{"data":{"id":"6831841633","attributes":{"primaryLocale":"en-US"}}}"#.utf8))
        }
        if method == "POST" && url.hasSuffix("/v1/betaBuildLocalizations") {
            return (201, Data(#"{"data":{"id":"loc-1"}}"#.utf8))
        }
        if method == "POST" && url.hasSuffix("/v1/betaAppReviewSubmissions") {
            return (201, Data(#"{"data":{"id":"sub-1"}}"#.utf8))
        }
        if method == "POST" && url.hasSuffix("/v1/builds/bld-55/relationships/betaGroups") {
            return (204, Data())
        }
        if method == "GET" && url.hasSuffix("/v1/builds/bld-55/buildBetaDetail") {
            let n = pollCount.withValue { $0 += 1; return $0 }
            let state = n == 1 ? "WAITING_FOR_BETA_REVIEW" : "IN_BETA_TESTING"
            return (200, Data(#"{"data":{"id":"det-55","attributes":{"externalBuildState":"\#(state)"}}}"#.utf8))
        }
        return (404, Data(#"{"errors":[{"status":"404","detail":"unexpected path"}]}"#.utf8))
    }

    let client = try AppStoreConnectClient(
        appId: "6831841633",
        issuerId: "issuer-1",
        keyId: "KEY123",
        pemKey: key.pemRepresentation,
        session: session,
        pollSeconds: 0.01
    )

    let stages = Box<[ASCStage]>([])
    try await client.distributeAndWaitForApproval(
        buildNumber: 55,
        version: "0.4.0",
        groupName: "Friends",
        whatToTest: "Bug fixes and other improvements"
    ) { stage, _ in
        stages.withValue { $0.append(stage) }
    }

    #expect(stages.value.contains(.processing))
    #expect(stages.value.contains(.review))
    #expect(stages.value.contains(.live))
    #expect(recorded.value.count == 9)
}

@Test func distributeAndWaitForApprovalPollsProcessingAndThrowsOnBetaRejection() async throws {
    let key = P256.Signing.PrivateKey()
    let session = makeStubSession()
    let processingPolls = Box<Int>(0)
    let reviewPolls = Box<Int>(0)

    StubURLProtocol.handler = { req in
        let method = req.httpMethod ?? "GET"
        let url = req.url!.absoluteString

        if method == "GET" && url.contains("/v1/apps/6831841633/betaGroups") {
            return (200, Data(#"{"data":[{"id":"grp-1","type":"betaGroups","attributes":{"name":"Friends","isInternalGroup":false}}]}"#.utf8))
        }
        if method == "GET" && url.contains("/v1/builds?filter%5Bapp%5D=6831841633") {
            let n = processingPolls.withValue { $0 += 1; return $0 }
            let state = n == 1 ? "PROCESSING" : "VALID"
            return (200, Data(#"{"data":[{"id":"bld-56","type":"builds","attributes":{"version":"56","processingState":"\#(state)"}}],"included":[{"id":"det-56","type":"buildBetaDetails","attributes":{"externalBuildState":"READY_FOR_BETA_SUBMISSION"}}]}"#.utf8))
        }
        if method == "GET" && url.hasSuffix("/v1/builds/bld-56/betaBuildLocalizations") {
            return (200, Data(#"{"data":[]}"#.utf8))
        }
        if method == "GET" && url.contains("/v1/apps/6831841633?fields%5Bapps%5D=primaryLocale") {
            return (200, Data(#"{"data":{"id":"6831841633","attributes":{"primaryLocale":"en-US"}}}"#.utf8))
        }
        if method == "POST" && url.hasSuffix("/v1/betaBuildLocalizations") {
            return (201, Data(#"{"data":{"id":"loc-1"}}"#.utf8))
        }
        if method == "POST" && url.hasSuffix("/v1/betaAppReviewSubmissions") {
            return (201, Data(#"{"data":{"id":"sub-1"}}"#.utf8))
        }
        if method == "POST" && url.hasSuffix("/v1/builds/bld-56/relationships/betaGroups") {
            return (204, Data())
        }
        if method == "GET" && url.hasSuffix("/v1/builds/bld-56/buildBetaDetail") {
            let n = reviewPolls.withValue { $0 += 1; return $0 }
            let state = n == 1 ? "IN_BETA_REVIEW" : "BETA_REJECTED"
            return (200, Data(#"{"data":{"id":"det-56","attributes":{"externalBuildState":"\#(state)"}}}"#.utf8))
        }
        return (404, Data(#"{"errors":[{"status":"404","detail":"unexpected path"}]}"#.utf8))
    }

    let client = try AppStoreConnectClient(
        appId: "6831841633",
        issuerId: "issuer-1",
        keyId: "KEY123",
        pemKey: key.pemRepresentation,
        session: session,
        pollSeconds: 0.01
    )

    let stages = Box<[ASCStage]>([])
    await #expect(throws: Error.self) {
        try await client.distributeAndWaitForApproval(
            buildNumber: 56,
            version: "0.4.0",
            groupName: "Friends",
            whatToTest: "Bug fixes"
        ) { stage, _ in
            stages.withValue { $0.append(stage) }
        }
    }
    #expect(processingPolls.value == 2)
    #expect(reviewPolls.value == 2)
    #expect(stages.value.contains(.processing))
    #expect(stages.value.contains(.review))
    #expect(!stages.value.contains(.live))
}

@Test func waitForProcessingReportsTestFlightReadinessAndLastStateOnTimeout() async throws {
    let key = P256.Signing.PrivateKey()
    let session = makeStubSession()

    StubURLProtocol.handler = { req in
        let method = req.httpMethod ?? "GET"
        let url = req.url!.absoluteString
        if method == "GET" && url.contains("/v1/apps/6831841633/betaGroups") {
            return (200, Data(#"{"data":[{"id":"grp-1","type":"betaGroups","attributes":{"name":"Friends","isInternalGroup":false}}]}"#.utf8))
        }
        if method == "GET" && url.contains("/v1/builds?filter%5Bapp%5D=6831841633") {
            return (200, Data(#"{"data":[{"id":"bld-61","type":"builds","attributes":{"version":"61","processingState":"VALID"}}]}"#.utf8))
        }
        return (404, Data(#"{"errors":[{"status":"404","detail":"unexpected path"}]}"#.utf8))
    }

    let client = try AppStoreConnectClient(
        appId: "6831841633",
        issuerId: "issuer-1",
        keyId: "KEY123",
        pemKey: key.pemRepresentation,
        session: session,
        pollSeconds: 0.01,
        processingTimeoutSeconds: 0.03
    )

    let messages = Box<[String]>([])
    do {
        try await client.distributeAndWaitForApproval(
            buildNumber: 61,
            version: "0.4.0",
            groupName: "Friends",
            whatToTest: "Bug fixes"
        ) { _, msg in
            messages.withValue { $0.append(msg) }
        }
        Issue.record("Expected processing timeout")
    } catch let err as ASCError {
        let desc = err.localizedDescription
        #expect(desc.contains("last state: VALID / pending"))
    }
    #expect(messages.value.contains("Apple finished processing; waiting for TestFlight readiness…"))
}

@Test func runStorePersistsLogsCheckpointsAndResumableState() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("shipyard-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let run = try RunStore.startRun(
        appName: "Harbor",
        repoPath: "/tmp/harbor",
        mode: .ship,
        source: "gui",
        buildNumber: 57,
        version: "0.4.0",
        commit: "abc1234",
        base: tmp
    )
    run.beginStep(.preflight)
    run.completeStep(.preflight, detail: "ASC OK")
    run.beginStep(.upload)
    run.log("Uploading Harbor.ipa…")
    run.completeStep(.upload, detail: "Uploaded 57")
    run.beginStep(.hooks)
    run.failStep(.hooks, error: "wrangler not found")

    let latest = RunStore.loadLatest(appName: "Harbor", base: tmp)
    #expect(latest?.status == .failed)
    #expect(latest?.failedStep == .hooks)
    #expect(latest?.error == "wrangler not found")
    #expect(latest?.completedSteps == [.preflight, .upload])

    let logText = try String(contentsOfFile: RunStore.latestLogURL(base: tmp).path, encoding: .utf8)
    #expect(logText.contains("Uploading Harbor.ipa…"))
    #expect(logText.contains("[FAIL] hooks: wrangler not found"))

    // Because .upload succeeded for build 57 and .push did not, it must be auto-resumable for build 57 (and NOT for build 58).
    let resumable = RunStore.resumableRun(appName: "Harbor", uploadedBuild: 57, base: tmp)
    #expect(resumable?.id == run.record.id)
    #expect(RunStore.resumableRun(appName: "Harbor", uploadedBuild: 58, base: tmp) == nil)
}

@Test func ascClientRetriesTransient503AndNetworkErrors() async throws {
    let key = P256.Signing.PrivateKey()
    let session = makeStubSession()
    let attempts = Box<Int>(0)

    StubURLProtocol.handler = { _ in
        let n = attempts.withValue { $0 += 1; return $0 }
        if n == 1 {
            throw URLError(.timedOut)
        }
        if n == 2 {
            return (503, Data(#"{"errors":[{"status":"503","title":"Service Unavailable"}]}"#.utf8))
        }
        return (200, Data(#"{"data":[{"id":"b1","attributes":{"version":"56"}}]}"#.utf8))
    }

    let client = try AppStoreConnectClient(
        appId: "6831841633",
        issuerId: "issuer-1",
        keyId: "KEY123",
        pemKey: key.pemRepresentation,
        session: session,
        pollSeconds: 0.01,
        maxRetries: 3,
        retryBaseDelaySeconds: 0.01
    )

    let latest = try await client.latestUploadedBuildNumber()
    #expect(latest == 56)
    #expect(attempts.value == 3)
}

@Test func coordinatedReleaseRequiresFreshMatchingLiveBuildInTheRequestedGroup() async throws {
    let responses = Box([
        #"{"data":[]}"#,
        #"{"data":[{"attributes":{"version":"7","processingState":"VALID","expired":false}}]}"#,
        #"{"data":[{"attributes":{"version":"8","processingState":"VALID","expired":true}}]}"#,
        #"{"data":[{"attributes":{"version":"8","processingState":"VALID","expired":false}}],"included":[{"type":"buildBetaDetails","attributes":{"externalBuildState":"PROCESSING"}}]}"#,
        #"{"data":[{"attributes":{"version":"8","processingState":"VALID","expired":false}}],"included":[{"type":"buildBetaDetails","attributes":{"externalBuildState":"IN_BETA_TESTING"}}]}"#,
    ])
    StubURLProtocol.handler = { request in
        let url = try #require(request.url)
        #expect(request.httpMethod == "GET")
        #expect(url.path == "/v1/builds")
        let filters = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(filters.contains(URLQueryItem(name: "filter[app]", value: "123")))
        #expect(filters.contains(URLQueryItem(name: "filter[version]", value: "8")))
        #expect(filters.contains(URLQueryItem(name: "filter[preReleaseVersion.version]", value: "1.2")))
        #expect(filters.contains(URLQueryItem(name: "filter[preReleaseVersion.platform]", value: "IOS")))
        #expect(filters.contains(URLQueryItem(name: "filter[betaGroups]", value: "friends-id")))
        let body = responses.withValue { $0.removeFirst() }
        return (200, Data(body.utf8))
    }

    let client = try AppStoreConnectClient(
        appId: "123", issuerId: "issuer-1", keyId: "KEY123",
        pemKey: P256.Signing.PrivateKey().pemRepresentation, session: makeStubSession()
    )
    let group = ASCPreflightReport(
        appName: "Sample", bundleId: "com.example.sample", primaryLocale: "en-US",
        betaGroupName: "Friends", betaGroupId: "friends-id", isInternalGroup: false,
        latestBuildVersion: nil, latestBuildProcessingState: nil, latestBuildExternalState: nil, checkedEndpoints: []
    )
    for expected in [false, false, false, false, true] {
        #expect(try await client.isLive(buildNumber: 8, version: "1.2", group: group) == expected)
    }
}
}

@Test func repoLockPreventsConcurrentRunsAndReleasesCleanly() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("shipyard-lock-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let lock1 = try RepoLock.acquire(repoPath: tmp.path, source: "gui")
    var threwBusy = false
    do {
        _ = try RepoLock.acquire(repoPath: tmp.path, source: "cli")
    } catch is RepoLock.LockError {
        threwBusy = true
    }
    #expect(threwBusy)

    lock1.release()
    let lock2 = try RepoLock.acquire(repoPath: tmp.path, source: "cli")
    lock2.release()
}

@Test func runStorePrunesOlderRuns() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("shipyard-prune-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    for i in 1...5 {
        _ = try RunStore.startRun(appName: "Harbor", repoPath: "/tmp/harbor", mode: .doctor, source: "cli", buildNumber: i, base: tmp)
    }
    RunStore.pruneOldRuns(keep: 3, base: tmp)
    #expect(RunStore.listRuns(limit: 10, base: tmp).count == 3)
}

@Test func testCommandPassesIPadFlagToXcodeGardenForIPadSimulators() {
    let asc = ASCConfig(appId: "1", issuerId: "issuer")
    let ipadEntry = AppEntry(
        name: "Atlas",
        repoPath: "/tmp/atlas",
        project: "apple/Atlas.xcodeproj",
        scheme: "Atlas",
        xcconfig: "apple/Atlas.xcconfig",
        exportOptions: "scripts/ExportOptions-appstore.plist",
        simulatorName: "iPad Pro 13-inch (M4)",
        asc: asc
    )
    let ipadCmd = ReleaseEngine.testCommand(
        entry: ipadEntry,
        projectPath: "/tmp/atlas/apple/Atlas.xcodeproj",
        derivedDataPath: "/tmp/atlas/.shipyard/DerivedData",
        gardenPath: "/tmp/atlas/.claude/skills/xcode-garden/garden.py"
    )
    #expect(ipadCmd.executable == "/usr/bin/python3")
    #expect(ipadCmd.args.contains("--ipad"))
    if let ipadIdx = ipadCmd.args.firstIndex(of: "--ipad"),
       let sepIdx = ipadCmd.args.firstIndex(of: "--") {
        #expect(ipadIdx < sepIdx)
    } else {
        Issue.record("Expected --ipad before -- in garden.py args")
    }

    let iphoneEntry = AppEntry(
        name: "Harbor",
        repoPath: "/tmp/harbor",
        project: "apple/Harbor.xcodeproj",
        scheme: "Harbor",
        xcconfig: "apple/Harbor.xcconfig",
        exportOptions: "scripts/ExportOptions-appstore.plist",
        simulatorName: "iPhone 17 Pro",
        asc: asc
    )
    let iphoneCmd = ReleaseEngine.testCommand(
        entry: iphoneEntry,
        projectPath: "/tmp/harbor/apple/Harbor.xcodeproj",
        derivedDataPath: "/tmp/harbor/.shipyard/DerivedData",
        gardenPath: "/tmp/harbor/.claude/skills/xcode-garden/garden.py"
    )
    #expect(iphoneCmd.executable == "/usr/bin/python3")
    #expect(!iphoneCmd.args.contains("--ipad"))

    let directCmd = ReleaseEngine.testCommand(
        entry: ipadEntry,
        projectPath: "/tmp/atlas/apple/Atlas.xcodeproj",
        derivedDataPath: "/tmp/atlas/.shipyard/DerivedData",
        gardenPath: nil
    )
    #expect(directCmd.executable == "/usr/bin/xcodebuild")
    #expect(directCmd.args.contains("platform=iOS Simulator,name=iPad Pro 13-inch (M4)"))
}
