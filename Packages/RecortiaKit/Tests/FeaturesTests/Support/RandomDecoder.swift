import Domain
import Foundation

/// Decodes any stored type from random values and records what the type asked for: its stored format as
/// the code reads it. A property or an enum case added later is covered without an edit here.
final class RandomDecoder {
    struct Read: Equatable {
        /// `Bool`, `Double`, …; `choice` for an enum of names, `case` for one with values, else `group`.
        var kind: String
        /// Asked for without checking first that it is there.
        var isRequired: Bool
        /// The names a `choice` or `case` can have.
        var names: Set<String> = []
    }

    /// By path from the root: `defaultFraming.background.solid._0`, with `[]` for the items of a list.
    private(set) var reads: [String: Read] = [:]
    private var random: SplitMix64
    private var optional: Set<String> = []
    /// Every word and text in the source of the stored types: the names of an enum's cases are among them.
    private let words: [String]
    private let numbers: [Double]
    private var caseNames: [ObjectIdentifier: [String]] = [:]
    /// What is still to come at each path before a choice comes again, so that none is missed.
    private var rounds: [String: [Int]] = [:]

    /// Numbers no picture needs, and a damaged file or a wrong calculation can hold.
    static let extremeNumbers = [
        0, -1, 1, 12, 1e-300, 1e9, -1e9, 1e18, 1e300, -1e300, .greatestFiniteMagnitude, .leastNonzeroMagnitude,
        .infinity,
        .nan, 2_147_483_648, 9.3e18,
    ]

    init(seed: UInt64, typesIn folder: String, numbers: [Double] = [0, 0.25, 0.5, 1, 2, 12, 1_400]) throws {
        random = SplitMix64(seed: seed)
        self.numbers = numbers
        let source = try SwiftSource.files(in: folder).values.joined(separator: "\n")
        words = Set(
            source.matches(of: #/[A-Za-z]\w*/#).map { String($0.output) }
                + source.matches(of: #/"([^"\n]{1,40})"/#).map { String($0.output.1) }
        ).sorted()
    }

    func next<Value: Decodable>(_ type: Value.Type) throws -> Value { try value(type, at: "") }

    fileprivate func number(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &random) }

    fileprivate func has(_ path: String) -> Bool {
        optional.insert(path)
        return Bool.random(using: &random)
    }

    fileprivate func anyCase<Key: CodingKey>(of type: Key.Type, at path: String) -> [Key] {
        let id = ObjectIdentifier(type)
        let names = caseNames[id] ?? words.filter { Key(stringValue: $0) != nil }
        caseNames[id] = names
        reads[path]?.kind = "case"
        reads[path]?.names.formUnion(names)
        return next(of: names.count, at: path).flatMap { Key(stringValue: names[$0]) }.map { [$0] } ?? []
    }

    fileprivate func value<Value: Decodable>(_ type: Value.Type, at path: String) throws -> Value {
        if let leaf = leaf(type) as? Value {
            note(path, kind: "\(type)")
            return leaf
        }
        if let named = type as? any RawRepresentable.Type, let (name, choice) = choose(named, at: path),
            let value = choice as? Value
        {
            note(path, kind: "choice", name: name)
            return value
        }
        note(path, kind: "group")
        // A type can refuse a value: an empty name, too many colours. Another draw is accepted.
        for _ in 0..<40 {
            if let value = try? Value(from: Level(store: self, path: path)) { return value }
        }
        return try Value(from: Level(store: self, path: path))
    }

    private func note(_ path: String, kind: String, name: String? = nil) {
        var read = reads[path] ?? Read(kind: kind, isRequired: !optional.contains(path))
        if let name { read.names.insert(name) }
        reads[path] = read
    }

    private func next(of count: Int, at place: String) -> Int? {
        // Two types can have a value of the same name, each with its own choices.
        let path = "\(place)/\(count)"
        if rounds[path]?.isEmpty != false { rounds[path] = Array(0..<count).shuffled(using: &random) }
        return rounds[path]?.popLast()
    }

    /// One of the names of an enum, or nil for another type with a raw value.
    private func choose<Choice: RawRepresentable>(_ type: Choice.Type, at path: String) -> (String, Any)? {
        let id = ObjectIdentifier(type)
        let names = caseNames[id] ?? words.filter { ($0 as? Choice.RawValue).flatMap(type.init(rawValue:)) != nil }
        caseNames[id] = names
        // A type that takes any text is no choice.
        guard names.count < words.count / 2, let index = next(of: names.count, at: path),
            let choice = (names[index] as? Choice.RawValue).flatMap(type.init(rawValue:))
        else { return nil }
        return (names[index], choice)
    }

    private func leaf(_ type: Any.Type) -> Any? {
        switch type {
        case is Bool.Type: Bool.random(using: &random)
        case is Int.Type: number(-3...40)
        case is UInt8.Type: UInt8(number(0...255))
        case is UInt32.Type: UInt32(number(0...4_000))
        case is UInt64.Type: UInt64(number(0...4_000))
        case is Double.Type: numbers.randomElement(using: &random) ?? 1.0
        case is String.Type: ["", "a", "Blue 2", "pt-Latn-BR", "{date} {time}"].randomElement(using: &random) ?? "a"
        case is Data.Type: Data([UInt8(number(0...255))])
        case is Date.Type: Date(timeIntervalSinceReferenceDate: Double(number(0...1_000_000)))
        case is UUID.Type:
            UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", number(0...1_000_000))) ?? UUID()
        default: nil
        }
    }
}

private struct Level: Decoder, SingleValueDecodingContainer {
    let store: RandomDecoder
    let path: String
    var codingPath: [any CodingKey] { [] }
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(Keys<Key>(level: self))
    }
    func unkeyedContainer() -> any UnkeyedDecodingContainer { Items(level: self, count: store.number(0...2)) }
    func singleValueContainer() -> any SingleValueDecodingContainer { self }
    func decodeNil() -> Bool { false }
    func decode<Value: Decodable>(_ type: Value.Type) throws -> Value { try store.value(type, at: path) }
}

private struct Keys<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let level: Level
    var codingPath: [any CodingKey] { [] }
    /// Only an enum asks for all keys, and expects the one of its case.
    var allKeys: [Key] { level.store.anyCase(of: Key.self, at: level.path) }

    private func path(_ key: any CodingKey) -> String {
        level.path.isEmpty ? key.stringValue : "\(level.path).\(key.stringValue)"
    }
    func contains(_ key: Key) -> Bool { level.store.has(path(key)) }
    func decodeNil(forKey key: Key) -> Bool { false }
    func decode<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws -> Value {
        try level.store.value(type, at: path(key))
    }
    func nestedContainer<Nested: CodingKey>(
        keyedBy type: Nested.Type, forKey key: Key
    ) -> KeyedDecodingContainer<Nested> {
        KeyedDecodingContainer(Keys<Nested>(level: Level(store: level.store, path: path(key))))
    }
    func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedDecodingContainer {
        Level(store: level.store, path: path(key)).unkeyedContainer()
    }
    func superDecoder() -> any Decoder { level }
    func superDecoder(forKey key: Key) -> any Decoder { Level(store: level.store, path: path(key)) }
}

private struct Items: UnkeyedDecodingContainer {
    let level: Level
    let count: Int?
    var codingPath: [any CodingKey] { [] }
    var currentIndex = 0
    var isAtEnd: Bool { currentIndex >= (count ?? 0) }
    private var item: Level { Level(store: level.store, path: level.path + "[]") }

    init(level: Level, count: Int) {
        self.level = level
        self.count = count
    }

    mutating func decodeNil() -> Bool { false }
    mutating func decode<Value: Decodable>(_ type: Value.Type) throws -> Value {
        currentIndex += 1
        return try level.store.value(type, at: item.path)
    }
    mutating func nestedContainer<Nested: CodingKey>(keyedBy type: Nested.Type) -> KeyedDecodingContainer<Nested> {
        currentIndex += 1
        return item.container(keyedBy: type)
    }
    mutating func nestedUnkeyedContainer() -> any UnkeyedDecodingContainer {
        currentIndex += 1
        return item.unkeyedContainer()
    }
    mutating func superDecoder() -> any Decoder {
        currentIndex += 1
        return item
    }
}
