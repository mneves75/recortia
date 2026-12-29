import Domain
import Foundation
import RecortiaFixtures
import Synchronization
import Testing

@testable import MacPlatform

/// An upload meets a repository of any kind, a server that answers anything, and a person who changes their
/// mind at any moment. Whatever happens, an image goes only where it may, and what is said about it is true.
/// Nothing here contacts GitHub: the session is the pretend server below.
@Suite("Upload: any repository, any answer, any moment to stop")
struct UploadAdversaryTests {
    private static let destination = GitHubDestination(owner: "Fixture-Owner", repository: "private.captures")
    private static let secret = "ghp_SYNTHETICTOKEN"

    @Test("An image goes only to a private repository, with permission, and the outcome is true", arguments: 0..<4)
    @MainActor
    func anyServerAnyMoment(part: UInt64) async throws {
        var random = SeededGenerator(seed: 0x6B17 + part)
        let token = try GitHubTokenStore.validatedToken(Self.secret)
        var outcomes: [String: Int] = [:]
        for round in 0..<250 {
            let server = PretendGitHub(&random)
            let bytes = Data(
                (0..<Int.random(in: 1...40, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) })
            let snapshot = TestSupport.snapshot(bytes: bytes)
            let intent = UUID()
            let path = "screenshots/\(intent.uuidString.lowercased()).png"
            let uploader = GitHubUploader(transport: GitHubURLTransport(makeSession: { server }))
            func upload() async -> Result<URL, GitHubUploadFailure> {
                let task = Task { () -> Result<URL, GitHubUploadFailure> in
                    do throws(GitHubUploadFailure) {
                        return .success(
                            try await uploader.upload(
                                snapshot, to: Self.destination, token: token, intent: intent,
                                isLive: { server.check(\.hasConsent) },
                                isCurrent: { server.check { $0.hasConsent && $0.isCurrent } }))
                    } catch { return .failure(error) }
                }
                server.cancel = { task.cancel() }
                return await task.value
            }

            let outcome = await upload()
            let name = "round \(round): \(server.story), \(outcome)"
            let sent = server.requests
            for request in sent { Self.checkRequest(request, bytes: bytes, path: path, name) }
            #expect(server.violations.isEmpty, "\(server.violations), \(name)")
            let puts = sent.count { $0.httpMethod == "PUT" }
            #expect(puts <= 1, "sent again by itself. \(name)")
            #expect(puts == 0 || server.isPrivate, "the image left for a repository that is not private. \(name)")
            let isStored = server.files[path] == GitHubUploader.blobSHA(bytes)
            switch outcome {
            case .success(let url):
                #expect(isStored, "reported as uploaded, and it is not there. \(name)")
                #expect(url.absoluteString == "https://github.com/Fixture-Owner/private.captures/blob/HEAD/\(path)")
                outcomes["uploaded", default: 0] += 1
            case .failure(let failure):
                #expect(!isStored || failure == .completionUnknown, "it is there, and nothing says so. \(name)")
                #expect(puts > 0 || failure != .completionUnknown, "nothing was sent, and it says maybe. \(name)")
                #expect(failure != .publicRepository || !server.isPrivate, "\(name)")
                if server.fault == nil, server.isPrivate {
                    #expect(server.isStopped, "nothing was wrong, and it failed. \(name)")
                }
                outcomes["\(failure)", default: 0] += 1
            }
            // Asked again with nothing in the way, the same intent ends with the one image, sent once at most.
            guard server.isPrivate else { continue }
            server.calmDown()
            let again = await upload()
            #expect(throws: Never.self, "asked again: \(again). \(name)") { try again.get() }
            #expect(server.files[path] == GitHubUploader.blobSHA(bytes), "\(name)")
            #expect(server.requests.count { $0.httpMethod == "PUT" } == (isStored ? 0 : 1), "\(name)")
        }
        #expect(outcomes.count >= 7 && outcomes["uploaded", default: 0] > 20, "too few kinds of outcome: \(outcomes)")
    }

    private static func checkRequest(_ request: URLRequest, bytes: Data, path: String, _ name: String) {
        let base = "https://api.github.com/repos/Fixture-Owner/private.captures"
        let address = request.url?.absoluteString ?? ""
        #expect(address == base || address == "\(base)/contents/\(path)", "\(address). \(name)")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(secret)", "\(name)")
        guard request.httpMethod == "PUT" else {
            #expect(request.httpMethod == "GET" && request.httpBody == nil, "\(name)")
            return
        }
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String] ?? [:]
        #expect(body["content"].flatMap { Data(base64Encoded: $0) } == bytes, "\(name)")
        #expect(Set(body.keys) == ["message", "content"] && !body.values.contains { $0.contains(secret) }, "\(name)")
    }

    // MARK: Tokens

    @Test("A pasted token is taken whole, called missing when nothing was pasted, and not valid otherwise")
    func anyPaste() {
        var random = SeededGenerator(seed: 0x70CE)
        let letters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        func characters(_ alphabet: [Character], _ count: Int) -> String {
            String((0..<count).compactMap { _ in alphabet.randomElement(using: &random) })
        }
        let spaces = Array(" \t\n\r\u{00A0}\u{2003}")
        for _ in 0..<3_000 {
            let around = (characters(spaces, .random(in: 0...3)), characters(spaces, .random(in: 0...3)))
            // Every kind a person can have: classic, fine-grained, and classic from before the prefixes.
            let token =
                [
                    "ghp_" + characters(letters, 36), "github_pat_" + characters(letters, 82),
                    characters(Array("0123456789abcdef"), 40),
                ].randomElement(using: &random) ?? ""
            #expect((try? GitHubTokenStore.validatedToken(around.0 + token + around.1))?.value == token)
            #expect(throws: GitHubUploadFailure.missingCredential) {
                try GitHubTokenStore.validatedToken(around.0 + around.1)
            }
            var damaged = Array(token)
            let place = Int.random(in: 1..<damaged.count, using: &random)
            damaged.insert([" ", "\n", "\u{0}", "é", "\u{7F}"].randomElement(using: &random) ?? " ", at: place)
            for other in [String(damaged), "gho_" + token.suffix(36), String(token.prefix(4)), "Bearer \(token)"] {
                #expect(throws: GitHubUploadFailure.invalidCredential, "\(other.debugDescription)") {
                    try GitHubTokenStore.validatedToken(other)
                }
            }
        }
    }

    @Test("A paste of any size is answered at once")
    func hugePaste() {
        for filler in [" ", "a", "é", "\n"] {
            let paste = String(repeating: filler, count: 40_000_000)
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            #expect(throws: GitHubUploadFailure.self) { try GitHubTokenStore.validatedToken(paste) }
            let milliseconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
            #expect(milliseconds < 20, "\(filler.debugDescription): \(milliseconds) ms")
        }
    }
}

/// A server with one repository and its files, in which at most one thing goes wrong and the person changes
/// their mind at most once.
private final class PretendGitHub: GitHubSession, Sendable {
    enum Fault: Hashable {
        case status(Int), dropped, droppedAfterwards, cutShort, somethingElse, wrongFile
    }

    enum Change: Hashable, CaseIterable { case withdraw, edit, cancel }

    /// When the person acts, for the request with this number.
    enum Moment: Hashable, CaseIterable { case duringTheCheck, beforeItStarts, whileItRuns }

    struct State {
        var hasConsent = true
        var isCurrent = true
        var isCanceled = false
        var repository: [String: any Sendable] = [:]
        var fault: (request: Int, kind: Fault)?
        var change: (request: Int, kind: Change, moment: Moment)?
        var files: [String: String] = [:]
        var requests: [URLRequest] = []
        var violations: [String] = []
        var cancel: @Sendable () -> Void = {}
    }

    private let state: Mutex<State>
    let isPrivate: Bool

    init(_ random: inout SeededGenerator) {
        var start = State()
        let others: [[String: any Sendable]] = [
            ["private": true, "visibility": "internal"], ["private": false, "visibility": "public"],
            ["private": false, "visibility": "private"], ["private": true], ["visibility": "private"],
        ]
        var repository: [String: any Sendable] = ["private": true, "visibility": "private"]
        if Int.random(in: 0...3, using: &random) == 0, let other = others.randomElement(using: &random) {
            repository = other
        }
        repository["archived"] = Int.random(in: 0...15, using: &random) == 0
        repository["full_name"] =
            Int.random(in: 0...7, using: &random) == 0
            ? "someone/else"
            : ["fixture-owner/Private.Captures", "Fixture-Owner/private.captures"].randomElement(using: &random)
        isPrivate =
            repository["private"] as? Bool == true && repository["visibility"] as? String == "private"
            && repository["archived"] as? Bool == false && repository["full_name"] as? String != "someone/else"
        start.repository = repository
        if Int.random(in: 0...1, using: &random) == 0 {
            let kinds: [Fault] = [
                .status(401), .status(403), .status(404), .status(409), .status(422), .status(429), .status(500),
                .status(302), .dropped, .droppedAfterwards, .cutShort, .somethingElse, .wrongFile,
            ]
            start.fault = (.random(in: 0...2, using: &random), kinds.randomElement(using: &random) ?? .dropped)
        }
        if Int.random(in: 0...1, using: &random) == 0 {
            start.change = (
                .random(in: 0...2, using: &random), Change.allCases.randomElement(using: &random) ?? .cancel,
                Moment.allCases.randomElement(using: &random) ?? .whileItRuns
            )
        }
        state = Mutex(start)
    }

    var cancel: @Sendable () -> Void {
        get { state.withLock(\.cancel) }
        set { state.withLock { $0.cancel = newValue } }
    }
    var requests: [URLRequest] { state.withLock(\.requests) }
    var violations: [String] { state.withLock(\.violations) }
    var files: [String: String] { state.withLock(\.files) }
    var fault: Fault? { state.withLock { $0.fault?.kind } }
    var isStopped: Bool { state.withLock { !$0.hasConsent || !$0.isCurrent || $0.isCanceled } }
    var story: String {
        state.withLock { "\($0.repository), fault \(String(describing: $0.fault)), \(String(describing: $0.change))" }
    }

    /// Nothing goes wrong any more, and the person agrees again.
    func calmDown() {
        state.withLock { state in
            (state.hasConsent, state.isCurrent, state.isCanceled) = (true, true, false)
            (state.fault, state.change, state.requests, state.violations) = (nil, nil, [], [])
        }
    }

    private func act(_ change: Change) {
        let cancel = state.withLock { state -> (@Sendable () -> Void)? in
            switch change {
            case .withdraw: state.hasConsent = false
            case .edit: state.isCurrent = false
            case .cancel:
                state.isCanceled = true
                return state.cancel
            }
            return nil
        }
        cancel?()
    }

    private func change(at moment: Moment, request: Int) -> Change? {
        state.withLock { state in
            guard let change = state.change, change.request == request, change.moment == moment else { return nil }
            return change.kind
        }
    }

    /// The app's answer to "may this start now?". A change of mind right after it has to wait for the main actor.
    @MainActor
    func check(_ isAllowed: (State) -> Bool) -> Bool {
        let (answer, number) = state.withLock { (isAllowed($0), $0.requests.count) }
        if let change = change(at: .duringTheCheck, request: number) { Task { @MainActor in self.act(change) } }
        return answer
    }

    // MARK: The session

    func task(for request: URLRequest, collector: GitHubResponseCollector) -> any GitHubSessionTask {
        PretendTask(server: self, request: request, collector: collector)
    }

    func finish() {}

    private struct PretendTask: GitHubSessionTask {
        let server: PretendGitHub
        let request: URLRequest
        let collector: GitHubResponseCollector

        func resume() { server.receive(request, collector) }
        func cancel() { collector.complete(error: URLError(.cancelled)) }
    }

    private func receive(_ request: URLRequest, _ collector: GitHubResponseCollector) {
        let isPut = request.httpMethod == "PUT"
        let (number, fault) = state.withLock { state -> (Int, Fault?) in
            let number = state.requests.count
            state.requests.append(request)
            if !Thread.isMainThread { state.violations.append("request \(number) started in another turn") }
            if !state.hasConsent { state.violations.append("request \(number) started without consent") }
            if isPut, !state.isCurrent { state.violations.append("an older image was sent") }
            if state.isCanceled { state.violations.append("request \(number) started after Cancel") }
            return (number, state.fault.flatMap { $0.request == number ? $0.kind : nil })
        }
        if let change = change(at: .whileItRuns, request: number) { act(change) }
        // The person acts while the main actor is busy, so the next request is already waiting for its turn.
        if let change = change(at: .beforeItStarts, request: number + 1) {
            Task { @MainActor in
                usleep(1_500)
                self.act(change)
            }
        }
        let (code, body) = answer(request, isPut: isPut, fault: fault)
        guard let code, let url = request.url,
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)
        else { return collector.complete(error: URLError(.networkConnectionLost)) }
        collector.receive(response: response)
        collector.receive(data: body, cancel: {})
        collector.complete(error: nil)
    }

    private func answer(_ request: URLRequest, isPut: Bool, fault: Fault?) -> (code: Int?, body: Data) {
        switch fault {
        case .dropped: return (nil, Data())
        case .status(let code): return (code, Data(#"{"message":"no"}"#.utf8))
        default: break
        }
        var (code, object) = state.withLock { state -> (Int, [String: any Sendable]) in
            guard let path = request.url?.path.split(separator: "/contents/", maxSplits: 1).dropFirst().first else {
                return (200, state.repository)
            }
            let link = "https://evil.example/\(request.value(forHTTPHeaderField: "Authorization") ?? "")"
            func file(_ sha: String) -> [String: any Sendable] { ["type": "file", "sha": sha, "html_url": link] }
            if !isPut {
                return state.files[String(path)].map { (200, file($0)) } ?? (404, ["message": "Not Found"])
            }
            let sent = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
            guard state.files[String(path)] == nil, let image = sent?["content"].flatMap({ Data(base64Encoded: $0) })
            else { return (422, ["message": "exists"]) }
            let sha = GitHubUploader.blobSHA(image)
            state.files[String(path)] = sha
            return (201, ["content": file(sha)])
        }
        switch fault {
        case .droppedAfterwards: return (nil, Data())
        case .somethingElse: object = ["content": "?", "private": "yes"]
        case .wrongFile:
            let other: [String: any Sendable] = ["type": "file", "sha": String(repeating: "0", count: 40)]
            if object["sha"] != nil { object = other }
            if object["content"] != nil { object["content"] = other }
        default: break
        }
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return (code, fault == .cutShort ? body.prefix(body.count / 2) : body)
    }
}
