import Domain
import Foundation

@testable import Features

/// Any task, whatever it returns.
protocol AnyTask: Sendable {
    var isCancelled: Bool { get }
    func finish() async
}

extension Task: AnyTask {
    func finish() async { _ = await result }
}

/// The tasks and write permissions that the models of a `World` hold, wherever they keep them.
@MainActor
struct ObjectGraph {
    private(set) var tasks: [(path: String, task: any AnyTask)] = []
    private(set) var leases: [(path: String, value: ExportLease)] = []
    private var seen: Set<ObjectIdentifier> = []

    init(_ world: World) {
        for (name, model) in world.models { visit(model, path: name) }
    }

    private mutating func visit(_ value: Any, path: String) {
        if let task = value as? any AnyTask { return tasks.append((path, task)) }
        if let lease = value as? ExportLease { return leases.append((path, lease)) }
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .class:
            // Only Features' own objects hold work; images, documents and services do not.
            guard String(reflecting: mirror.subjectType).hasPrefix("Features."),
                seen.insert(ObjectIdentifier(value as AnyObject)).inserted
            else { return }
        case .struct:
            let name = String(reflecting: mirror.subjectType)
            guard name.hasPrefix("Features.") || name.hasPrefix("(") else { return }
        default: break
        }
        for (index, child) in mirror.children.enumerated() {
            visit(child.value, path: "\(path).\(child.label ?? "\(index)")")
        }
    }
}

/// What the views can see of the models, as text.
@MainActor
struct PublicState {
    private var values: [String: Any] = [:]

    init(_ world: World) {
        for (name, model) in world.models {
            for child in Mirror(reflecting: model).children {
                guard let label = child.label.map({ $0.hasPrefix("_") ? String($0.dropFirst()) : $0 }),
                    Self.names.contains(label)
                else { continue }
                values["\(name).\(label)"] = child.value
            }
        }
    }

    func changes(from other: PublicState) -> [(name: String, old: String, value: String)] {
        values.sorted { $0.key < $1.key }.compactMap { name, value in
            let old = other.values[name]
            if let old, Self.isSame(old, value) { return nil }
            return (name, other.text(of: name), text(of: name))
        }
    }

    /// Each value without what is in it: what is there, what is on, and which case it is.
    var outline: [String: String] {
        values.filter { !($0.value is UUID) }
            .mapValues { value in String(String(describing: value).prefix { $0.isLetter }) }
    }

    func text(of name: String) -> String {
        values[name].map { String(String(describing: $0).prefix(120)) } ?? "-"
    }

    private static func isSame(_ a: Any, _ b: Any) -> Bool {
        func equals<Value: Equatable>(_ a: Value) -> Bool { a == b as? Value }
        if let a = a as? any Equatable { return equals(a) }
        return String(describing: a) == String(describing: b)
    }

    /// The names of all public variables of Features, read from its sources.
    private static let names: Set<String> = {
        let sources = (try? SwiftSource.files(in: "Packages/RecortiaKit/Sources/Features")) ?? [:]
        return Set(
            sources.values.flatMap {
                $0.matches(of: /\bpublic(?:\s+(?:private|internal)\(set\))?\s+var\s+(\w+)/).map { String($0.output.1) }
            })
    }()
}

extension World {
    var models: [(String, Any)] {
        [
            ("capture", capture), ("scroll", scroll), ("quickActions", quickActions), ("export", export),
            ("pins", pins), ("importer", importer), ("closedCapture", closedCapture), ("library", library),
            ("settings", settings),
        ] + editors.enumerated().map { ("editor\($0.offset)", $0.element) }
    }
}
