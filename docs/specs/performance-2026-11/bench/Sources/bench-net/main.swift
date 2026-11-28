// Frozen network/payload benchmark for github_upload_payload_8m (swarm hillclimb 2026-11).
// Built with -c release -Xswiftc -enable-testing so it can inject an in-memory GitHubTransport
// against unmodified main (ad980f5) without affecting primary `bench` release optimizations.
// Usage: bench-net github_upload_payload_8m [iterations]
import CoreGraphics
import CryptoKit
import Darwin
import Domain
import Foundation
import Imaging
@testable import MacPlatform
import RecortiaFixtures
import Synchronization

struct Sample {
    var cpuMs: Double
    var wallMs: Double
}

func cpuNow() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    let user = Double(u.ru_utime.tv_sec) * 1000 + Double(u.ru_utime.tv_usec) / 1000
    let sys = Double(u.ru_stime.tv_sec) * 1000 + Double(u.ru_stime.tv_usec) / 1000
    return user + sys
}

func footprint() -> (current: Double, peak: Double) {
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    guard ok == 0 else { return (0, 0) }
    return (
        Double(info.ri_phys_footprint) / 1_048_576,
        Double(info.ri_lifetime_max_phys_footprint) / 1_048_576
    )
}

func median(_ xs: [Double]) -> Double {
    let s = xs.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

final class MockGitHubTransport: GitHubTransport, Sendable {
    let expectedBlobSHA: String
    let lastPutBody = Mutex<Data>(Data())

    init(expectedBlobSHA: String) {
        self.expectedBlobSHA = expectedBlobSHA
    }

    func send(_ request: URLRequest, mayStart: @escaping @MainActor @Sendable () -> Bool) async throws
        -> GitHubResponse
    {
        guard await mayStart() else { throw GitHubUploadFailure.staleDocument }
        if request.httpMethod == "PUT" {
            let body = request.httpBody ?? Data()
            lastPutBody.withLock { $0 = body }
            let resp = #"{"content":{"sha":"\#(expectedBlobSHA)","type":"file"}}"#
            return GitHubResponse(statusCode: 201, body: Data(resp.utf8))
        }
        if request.url?.path.contains("/contents/") == true {
            return GitHubResponse(statusCode: 404, body: Data("{}".utf8))
        }
        // Include both private:true and visibility:"private" so this works on both main and post-PLAT-BASE-02.
        let repo = #"{"private":true,"visibility":"private","archived":false,"full_name":"bench-owner/bench-repo"}"#
        return GitHubResponse(statusCode: 200, body: Data(repo.utf8))
    }
}

struct WirePayload: Decodable {
    let message: String
    let content: String
}

let args = CommandLine.arguments
let scenario = args.count > 1 ? args[1] : "github_upload_payload_8m"
guard scenario == "github_upload_payload_8m" else {
    fputs("bench-net only supports github_upload_payload_8m\n", stderr)
    exit(2)
}
let iterations = args.count > 2 ? Int(args[2])! : 5

// Produce a deterministic ~7-8 MiB JPEG ShareSnapshot (strictly <= 8 MiB GitHubUploader limit)
// using JPEG q=1.0 so input bytes stay 100% identical across PNG codec optimizations.
let store = ImageStore()
let pipeline = ExportPipeline(renderer: PrivacyRenderer(store: store))
let photo = try ChartFixture.photographic(width: 2400, height: 1620)
let asset = await store.insert(try ImageDecoder.canonicalize(photo), origin: .imported)
let session = DocumentSession(document: Document(asset: asset))
let snapshot = try await pipeline.snapshot(
    of: session, options: ExportOptions(format: .jpeg(quality: 1.0)),
    date: Date(timeIntervalSince1970: 1_790_000_000))
guard snapshot.bytes.count >= 5_000_000 && snapshot.bytes.count <= GitHubUploader.maximumImageBytes else {
    fputs("unexpected snapshot size: \(snapshot.bytes.count) (limit \(GitHubUploader.maximumImageBytes))\n", stderr)
    exit(1)
}

let blobSHA = GitHubUploader.blobSHA(snapshot.bytes)
let transport = MockGitHubTransport(expectedBlobSHA: blobSHA)
let uploader = GitHubUploader(transport: transport)
let destination = GitHubDestination(owner: "bench-owner", repository: "bench-repo")
let token = try GitHubTokenStore.validatedToken("ghp_0123456789abcdef0123456789abcdef0123")
let intent = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

let setup = footprint()

// Warm-up
_ = try await uploader.upload(snapshot, to: destination, token: token, intent: intent, isLive: { true }, isCurrent: { true })

var samples: [Sample] = []
samples.reserveCapacity(iterations)
for _ in 0..<iterations {
    let c0 = cpuNow()
    let t0 = ContinuousClock.now
    _ = try await uploader.upload(
        snapshot, to: destination, token: token, intent: intent, isLive: { true }, isCurrent: { true })
    let wall = ContinuousClock.now - t0
    let ms = Double(wall.components.seconds) * 1000 + Double(wall.components.attoseconds) / 1e15
    samples.append(Sample(cpuMs: cpuNow() - c0, wallMs: ms))
}

let putBody = transport.lastPutBody.withLock { $0 }
let decodedPayload = try JSONDecoder().decode(WirePayload.self, from: putBody)
guard let decodedBytes = Data(base64Encoded: decodedPayload.content), decodedBytes == snapshot.bytes else {
    fputs("github_upload_payload_8m: PUT JSON base64 payload did not roundtrip to snapshot.bytes\n", stderr)
    exit(1)
}
let fp = footprint()
let result: [String: Any] = [
    "scenario": scenario,
    "n": samples.count,
    "cpu_ms_median": median(samples.map(\.cpuMs)),
    "wall_ms_median": median(samples.map(\.wallMs)),
    "cpu_ms_min": samples.map(\.cpuMs).min()!,
    "wall_ms_min": samples.map(\.wallMs).min()!,
    "peak_footprint_mb": fp.peak,
    "peak_over_setup_mb": max(0, fp.peak - setup.current),
    "setup_peak_mb": setup.peak,
    "bytes": Double(putBody.count),
    "bytes_in": Double(snapshot.bytes.count),
    "digest": sha256Hex(decodedBytes),
]
let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
print(String(decoding: data, as: UTF8.self))
