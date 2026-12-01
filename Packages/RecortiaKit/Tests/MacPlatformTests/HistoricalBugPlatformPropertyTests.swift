import Domain
import Foundation
import RecortiaFixtures
import Testing

@testable import MacPlatform

@Suite("Historical bug property tests (MacPlatform)")
struct HistoricalBugPlatformPropertyTests {
    @MainActor
    private final class FuzzSealStore: SealSecretStore {
        var secret: SealSecret?
        var failSaves = false

        func load() -> SealSecret? { secret }

        func save(_ secret: SealSecret) -> Bool {
            guard !failSaves else { return false }
            self.secret = secret
            return true
        }

        func remove() { secret = nil }
    }

    private actor FuzzGitHubTransport: GitHubTransport {
        var replies: [GitHubResponse]
        private(set) var sentMethods: [String] = []

        init(_ replies: [GitHubResponse]) { self.replies = replies }

        func send(_ request: URLRequest, mayStart: @escaping @MainActor @Sendable () -> Bool) async throws
            -> GitHubResponse
        {
            guard await mayStart() else { throw GitHubUploadFailure.staleDocument }
            sentMethods.append(request.httpMethod ?? "GET")
            guard !replies.isEmpty else { throw URLError(.notConnectedToInternet) }
            return replies.removeFirst()
        }
    }

    private static func randomInt(_ rng: inout SeededGenerator, in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &rng)
    }

    @Test("SafeFilename.sanitize: path traversal, hidden-dot, control chars, and 255-byte UTF-8 cap fuzzer")
    func safeFilenameSanitizationFuzzer() {
        var rng = SeededGenerator(seed: 0x5AFE_0001)
        let fragments = [
            "", ".", "..", "...", "../", "../../etc/passwd", "/tmp/evil.png", "a/b/c",
            "foo:bar", "  .hidden.png  ", "\u{0000}\u{0007}\u{001F}", "café", "🖼️", "スクリーンショット",
            String(repeating: "a", count: 300), String(repeating: "é", count: 160),
            String(repeating: "🔥", count: 80),
        ]
        let extensions = ["png", "jpg", "heic", String(repeating: "x", count: 260)]

        for _ in 0..<300 {
            let count = Self.randomInt(&rng, in: 1...4)
            var raw = ""
            for _ in 0..<count {
                raw += fragments[Self.randomInt(&rng, in: 0...(fragments.count - 1))]
            }
            if (rng.next() & 3) == 0 {
                raw += ".\(extensions[Self.randomInt(&rng, in: 0...(extensions.count - 1))])"
            }
            let fallback = extensions[Self.randomInt(&rng, in: 0...2)]
            let sanitized = SafeFilename.sanitize(raw, fallbackExtension: fallback)

            #expect(!sanitized.isEmpty)
            #expect(sanitized != "." && sanitized != "..")
            #expect(!sanitized.contains("/"))
            #expect(!sanitized.contains(":"))
            #expect(!sanitized.hasPrefix("."))
            #expect(sanitized.first?.isWhitespace != true)
            #expect(sanitized.last?.isWhitespace != true)
            #expect(!sanitized.unicodeScalars.contains { $0.properties.generalCategory == .control })
            #expect(sanitized.utf8.count <= SafeFilename.maxBytes)
        }
    }

    @Test("FileSink (SEC-04/SEC-05): rejects bad URLs, prevents overwrites, and leaves zero staging dirs")
    func fileSinkStageAndSaveSafetyProperties() throws {
        var rng = SeededGenerator(seed: 0xF11E_0002)
        let sink = FileSink()
        let snapshot = TestSupport.snapshot()

        // Bad / non-file / traversal component URLs always fail with EINVAL.
        let badURLs: [URL?] = [
            URL(string: "https://example.com/shot.png"),
            URL(string: "ftp://example.com/shot.png"),
            URL(fileURLWithPath: "/tmp/."),
            URL(fileURLWithPath: "/tmp/.."),
            URL(fileURLWithPath: "/"),
        ]
        for bad in badURLs.compactMap({ $0 }) {
            #expect(throws: SinkError.writeFailed(code: Int(EINVAL))) {
                _ = try sink.save(snapshot, to: bad, overwrite: false)
            }
        }

        let dir = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(dir) }

        var expectedFiles: Set<String> = []
        for i in 0..<6 {
            let rawName = "../evil:\(i) .png"
            let cleanName = SafeFilename.sanitize(rawName, fallbackExtension: "png")
            let target = dir.appendingPathComponent(cleanName)
            let saved = try sink.save(snapshot, to: target, overwrite: false)
            expectedFiles.insert(saved.lastPathComponent)
            #expect(try Data(contentsOf: saved) == snapshot.bytes)

            // Overwrite: false must refuse and preserve exact bytes.
            let marker = Data("preserved-\(i)-\(rng.next())".utf8)
            try marker.write(to: saved)
            #expect(throws: SinkError.destinationExists) {
                _ = try sink.save(snapshot, to: saved, overwrite: false)
            }
            #expect(try Data(contentsOf: saved) == marker)

            // saveUnique creates a distinct file and leaves no .recortia-* staging directories.
            let unique = try sink.saveUnique(snapshot, in: dir)
            expectedFiles.insert(unique.lastPathComponent)
            #expect(unique != saved)
            #expect(try Data(contentsOf: unique) == snapshot.bytes)
        }

        let entries = TestSupport.directoryEntries(dir)
        #expect(entries.filter { $0.hasPrefix(".recortia-") }.isEmpty, "leftover staging directory in \(entries)")
        #expect(Set(entries) == expectedFiles)
    }

    @Test("PreferenceSeal (SEC-01/14/35): randomized replay, bit-flip tampering, and failed-save invalidation fuzzer")
    @MainActor
    func preferenceSealTamperingAndReplayFuzzer() throws {
        var rng = SeededGenerator(seed: 0x5EA1_0003)
        for trial in 0..<40 {
            let store = FuzzSealStore()
            let seal = PreferenceSeal(store: store)
            var history: [(data: Data, tag: Data)] = []

            for step in 0..<15 {
                let payloadLen = Self.randomInt(&rng, in: 16...96)
                let payload = Data((0..<payloadLen).map { _ in rng.byte() })

                if step == 10 && trial % 3 == 0 {
                    // Simulate Keychain save failure: seal must fail and invalidate prior generation.
                    store.failSaves = true
                    #expect(seal.seal(payload) == nil)
                    for old in history {
                        #expect(!seal.verify(old.data, seal: old.tag))
                    }
                    store.failSaves = false
                    history.removeAll()
                    continue
                }

                let tag = try #require(seal.seal(payload))
                #expect(seal.verify(payload, seal: tag))

                // Every prior sealed (data, tag) pair from an earlier generation must fail (anti-replay).
                for prior in history {
                    #expect(!seal.verify(prior.data, seal: prior.tag), "trial \(trial) step \(step): replay verified!")
                }

                // Random single-bit flip in payload or tag must fail verification.
                var flippedPayload = payload
                let pIdx = Self.randomInt(&rng, in: 0...(payload.count - 1))
                flippedPayload[pIdx] ^= 1 << UInt8(Self.randomInt(&rng, in: 0...7))
                #expect(!seal.verify(flippedPayload, seal: tag))

                var flippedTag = tag
                let tIdx = Self.randomInt(&rng, in: 0...(tag.count - 1))
                flippedTag[tIdx] ^= 1 << UInt8(Self.randomInt(&rng, in: 0...7))
                #expect(!seal.verify(payload, seal: flippedTag))

                history.append((payload, tag))
            }
        }
    }

    @Test("GitHubUploader & ExternalLinkPolicy (SEC-03/SEC-10): internal/public repos and dirty URLs always rejected")
    func gitHubRepositoryVisibilityAndURLFuzzer() async throws {
        var rng = SeededGenerator(seed: 0x617B_0004)
        let snapshot = TestSupport.snapshot()
        let token = try GitHubTokenStore.validatedToken("ghp_synthetic")
        let destination = GitHubDestination(owner: "fixture-owner", repository: "private-captures")

        let cases: [(priv: Bool, vis: String?, archived: Bool, fullName: String, expectedError: GitHubUploadFailure)] =
            [
                (true, "internal", false, "fixture-owner/private-captures", .publicRepository),
                (true, "public", false, "fixture-owner/private-captures", .publicRepository),
                (false, "private", false, "fixture-owner/private-captures", .publicRepository),
                (true, nil, false, "fixture-owner/private-captures", .invalidResponse),
                (true, "private", true, "fixture-owner/private-captures", .invalidResponse),
                (true, "private", false, "other-owner/private-captures", .invalidResponse),
            ]

        for (priv, vis, archived, fullName, expected) in cases {
            let visJSON = vis.map { #""visibility":"\#($0)","# } ?? ""
            let body =
                #"{"private":\#(priv),\#(visJSON)"archived":\#(archived),"full_name":"\#(fullName)"}"#
            let transport = FuzzGitHubTransport([GitHubResponse(statusCode: 200, body: Data(body.utf8))])
            await #expect(throws: expected) {
                _ = try await GitHubUploader(transport: transport).upload(
                    snapshot, to: destination, token: token, intent: UUID(), isLive: { true }, isCurrent: { true })
            }
            let methods = await transport.sentMethods
            #expect(methods == ["GET"], "must abort before contents lookup or PUT")
        }

        // Bad GitHubDestination owner/repo strings never send any network request.
        let badComponents = ["", ".", "..", "a/b", "owner with space", "owner?x=1", "owner#frag"]
        for _ in 0..<25 {
            let owner = badComponents[Self.randomInt(&rng, in: 0...(badComponents.count - 1))]
            let repo = badComponents[Self.randomInt(&rng, in: 0...(badComponents.count - 1))]
            let badDest = GitHubDestination(owner: owner, repository: repo)
            let transport = FuzzGitHubTransport([])
            await #expect(throws: GitHubUploadFailure.invalidDestination) {
                _ = try await GitHubUploader(transport: transport).upload(
                    snapshot, to: badDest, token: token, intent: UUID(), isLive: { true }, isCurrent: { true })
            }
            #expect(await transport.sentMethods.isEmpty)
        }
    }
}
