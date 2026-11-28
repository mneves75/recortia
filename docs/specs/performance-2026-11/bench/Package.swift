// swift-tools-version: 6.2
// Frozen perf harness for the 2026-11 swarm hillclimb (docs/specs/performance-2026-11).
// Never shipped: no app target or gate depends on it. Synthetic RecortiaFixtures inputs only.
import PackageDescription

let package = Package(
    name: "RecortiaBench",
    platforms: [.macOS("26.0")],
    dependencies: [.package(path: "../../../../Packages/RecortiaKit")],
    targets: [
        .executableTarget(
            name: "bench",
            dependencies: [
                .product(name: "Domain", package: "RecortiaKit"),
                .product(name: "Imaging", package: "RecortiaKit"),
                .product(name: "Features", package: "RecortiaKit"),
                .product(name: "MacPlatform", package: "RecortiaKit"),
                .product(name: "RecortiaFixtures", package: "RecortiaKit"),
            ]),
        // Separate executable for github_upload_payload_8m, built with -Xswiftc -enable-testing
        // so it can inject an in-memory GitHubTransport against unmodified main (ad980f5) without
        // affecting full release optimization of the primary `bench` target.
        .executableTarget(
            name: "bench-net",
            dependencies: [
                .product(name: "Domain", package: "RecortiaKit"),
                .product(name: "Imaging", package: "RecortiaKit"),
                .product(name: "MacPlatform", package: "RecortiaKit"),
                .product(name: "RecortiaFixtures", package: "RecortiaKit"),
            ]),
    ]
)
