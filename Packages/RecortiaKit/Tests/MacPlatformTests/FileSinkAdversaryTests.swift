import Domain
import Foundation
import Testing

@testable import MacPlatform

/// Lets another program act in the save folder at every step of every kind of save (FR-07, EXP-02).
///
/// Whatever it does and whenever, no file of somebody else is lost or changed, a save that succeeds
/// left the snapshot under the name it returned, a save that fails names everything it left, and the
/// snapshot is never readable by more people than the file it replaces. `FileSinkTests` says what each
/// known case does; this says what no case may do.
@Suite("Another program in the save folder, at every step of a save")
struct FileSinkAdversaryTests {
    enum Volume: CaseIterable {
        /// APFS: owners, exclusive rename and swap.
        case full
        /// Some shares: no swap and no second names.
        case withoutSwap
        /// exFAT, FAT32 and other shares: no owners either.
        case withoutOwners

        var traits: VolumeTraits {
            switch self {
            case .full: VolumeTraits(exclusiveRename: true, swap: true, enforcesOwners: true)
            case .withoutSwap: VolumeTraits(exclusiveRename: true, swap: false, enforcesOwners: true)
            case .withoutOwners: VolumeTraits(exclusiveRename: false, swap: false, enforcesOwners: false)
            }
        }
    }

    enum Save: CaseIterable {
        case new, unique
        case overwrite
        /// Replaces a file that belongs to another account, or to a group that cannot be kept.
        case overwriteOfAnotherOwner, overwriteOfAnotherGroup

        var replaces: Bool { self != .new && self != .unique }
    }

    /// The steps of a save, by the `POSIXFileSystem` hook that runs there.
    enum Step: String, CaseIterable {
        case afterResolve, afterStageCreate, beforeStageClearACL, afterSync, beforePublish, afterReplaceStep
        case afterSwap, afterProbe, afterPublish, afterClaim, afterClaimWrite, afterReadBack
    }

    enum Act: CaseIterable {
        /// Puts a file of its own, or a link to one, under the name that is saved.
        case takesTheName, linksTheName
        case removesTheName
        /// Does the same to the file or folder that the save made and works on.
        case takesTheStage, linksTheStage
        case appendsToTheStage
        case givesTheStageASecondName
        /// Leaves a file in the folder that the save made for itself.
        case entersTheStageFolder
        case swapsTheStageFolder
        case swapsTheSaveFolder
        /// The save folder is chosen through a link, which now leads elsewhere.
        case retargetsTheFolderLink
    }

    @Test("The steps cover every hook of the file system")
    func everyHookIsAStep() {
        let hooks = Mirror(reflecting: POSIXFileSystem()).children
            .filter { type(of: $0.value) == ((URL) -> Void).self }.compactMap(\.label)
        #expect(hooks.sorted() == Step.allCases.map(\.rawValue).sorted())
    }

    @Test("Nobody loses a file and nothing stays unnamed", arguments: Volume.allCases, Save.allCases)
    func whateverHappens(volume: Volume, save: Save) throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeDirectory(root) }
        // Whatever is made below lets everybody read it, unless the save prevents that.
        try Self.letEverybodyRead(root)
        let quiet = try Scene(in: root, volume: volume, save: save, step: nil, act: .takesTheName)
        #expect(quiet.run() == [], "nobody else is there")
        try #require(quiet.steps.count >= 4, "the save calls its hooks: \(quiet.steps)")
        for step in quiet.steps {
            for act in Act.allCases where act != .givesTheStageASecondName || volume == .full {
                let scene = try Scene(in: root, volume: volume, save: save, step: step, act: act)
                for problem in scene.run() { Issue.record("\(volume), \(save), \(act) \(step): \(problem)") }
            }
        }
    }

    private static func letEverybodyRead(_ folder: URL) throws {
        let chmod = Process()
        chmod.executableURL = URL(filePath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone allow read,file_inherit,directory_inherit", folder.path]
        try chmod.run()
        chmod.waitUntilExit()
        try #require(chmod.terminationStatus == 0, "control: the folder's entry could not be set")
    }
}

/// One save with one act of the other program.
private final class Scene {
    private let folder: URL
    /// The way the save folder was chosen.
    private let link: URL
    private let home: URL
    private let victim: URL
    private let volume: FileSinkAdversaryTests.Volume
    private let save: FileSinkAdversaryTests.Save
    /// When the other program acts; nil: never.
    private let step: FileSinkAdversaryTests.Step?
    private let act: FileSinkAdversaryTests.Act
    private let snapshot = TestSupport.snapshot(suggestedFilename: "shot.png")
    private let prior = Data("the file that was there".utf8)
    private(set) var steps: Set<FileSinkAdversaryTests.Step> = []
    private var hasActed = false
    /// The contents of the other program's files, by what it did.
    private var foreign: [Data] = []
    private var problems: [String] = []

    private var name: URL { folder.appending(path: "shot.png") }

    init(
        in root: URL, volume: FileSinkAdversaryTests.Volume, save: FileSinkAdversaryTests.Save,
        step: FileSinkAdversaryTests.Step?, act: FileSinkAdversaryTests.Act
    ) throws {
        home = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        folder = home.appending(path: "Captures", directoryHint: .isDirectory)
        link = home.appending(path: "Link", directoryHint: .isDirectory)
        victim = home.appending(path: "victim.txt")
        (self.volume, self.save, self.step, self.act) = (volume, save, step, act)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        try Self.theirs("victim").write(to: victim)
        guard save.replaces else { return }
        try prior.write(to: name)
        // What others may read in the old file they may not read in a file that is now this person's.
        let mode = save == .overwrite ? 0o600 : 0o644
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: name.path)
        if save == .overwrite { Self.removeACL(name) }
    }

    private static func theirs(_ what: String) -> Data { Data("somebody else's: \(what)".utf8) }

    func run() -> [String] {
        var system = POSIXFileSystem()
        system.volumeTraits = { [volume] _ in volume.traits }
        if volume == .withoutOwners {
            system.changeMode = { _, _ in
                errno = EPERM
                return -1
            }
        }
        if save == .overwriteOfAnotherOwner { system.saver = geteuid() &+ 1 }
        if save == .overwriteOfAnotherGroup { giveAnotherGroup(to: &system) }
        system.afterResolve = { [self] in reach(.afterResolve, $0) }
        system.afterStageCreate = { [self] in reach(.afterStageCreate, $0) }
        system.beforeStageClearACL = { [self] in reach(.beforeStageClearACL, $0) }
        system.afterSync = { [self] in reach(.afterSync, $0) }
        system.beforePublish = { [self] in reach(.beforePublish, $0) }
        system.afterReplaceStep = { [self] in reach(.afterReplaceStep, $0) }
        system.afterSwap = { [self] in reach(.afterSwap, $0) }
        system.afterProbe = { [self] in reach(.afterProbe, $0) }
        system.afterPublish = { [self] in reach(.afterPublish, $0) }
        system.afterClaim = { [self] in reach(.afterClaim, $0) }
        system.afterClaimWrite = { [self] in reach(.afterClaimWrite, $0) }
        system.afterReadBack = { [self] in reach(.afterReadBack, $0) }
        let sink = FileSink(fileSystem: system)
        let outcome: Result<URL, SinkError>
        do throws(SinkError) {
            outcome = .success(
                try save == .unique
                    ? sink.saveUnique(snapshot, in: link)
                    : sink.save(snapshot, to: link.appending(path: "shot.png"), overwrite: save.replaces))
        } catch {
            outcome = .failure(error)
        }
        check(outcome)
        return problems
    }

    /// The old file has a group of this person that new files do not get, and that cannot be given on.
    private func giveAnotherGroup(to system: inout POSIXFileSystem) {
        var status = stat()
        guard stat(name.path, &status) == 0 else { return }
        var groups = [gid_t](repeating: 0, count: Int(NGROUPS_MAX))
        let count = getgroups(Int32(groups.count), &groups)
        let found = groups.prefix(Int(max(0, count))).contains {
            $0 != status.st_gid && chown(name.path, uid_t.max, $0) == 0
        }
        if !found { problems.append("control: this account has only one group") }
        system.changeGroup = { _, _ in
            errno = EPERM
            return -1
        }
    }

    // MARK: The other program

    private func reach(_ here: FileSinkAdversaryTests.Step, _ url: URL) {
        checkAccess(here)
        steps.insert(here)
        guard here == step, !hasActed else { return }
        hasActed = true
        let files = FileManager.default
        let stage = url
        let aside = home.appending(path: "aside")
        switch act {
        case .takesTheName: put("name", at: name)
        case .linksTheName: link(at: name)
        case .removesTheName:
            throwsAwayWhatIs(at: name)
            try? files.removeItem(at: name)
        case .takesTheStage: put("stage", at: stage)
        case .linksTheStage: link(at: stage)
        case .appendsToTheStage:
            guard let handle = try? FileHandle(forWritingTo: stage) else { return }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("more".utf8))
            try? handle.close()
            appended = true
        case .givesTheStageASecondName: try? files.linkItem(at: stage, to: home.appending(path: "second name"))
        case .entersTheStageFolder:
            guard let made = stageFolder else { return }
            put("guest", at: made.appending(path: "guest"))
        case .swapsTheStageFolder:
            guard let made = stageFolder, (try? files.moveItem(at: made, to: aside)) != nil else { return }
            try? files.createDirectory(at: made, withIntermediateDirectories: false)
            noteAccess(to: made)
            // Empty or not: the folder is somebody else's either way.
            if save != .unique { put("other folder", at: made.appending(path: "stage")) }
        case .swapsTheSaveFolder:
            guard (try? files.moveItem(at: folder, to: aside)) != nil else { return }
            try? files.createDirectory(at: folder, withIntermediateDirectories: false)
            put("other save folder", at: name)
        case .retargetsTheFolderLink:
            let elsewhere = home.appending(path: "Elsewhere", directoryHint: .isDirectory)
            try? files.createDirectory(at: elsewhere, withIntermediateDirectories: false)
            try? files.removeItem(at: link)
            try? files.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        }
    }

    /// The other program itself threw away what the save must keep, or changed what it made.
    private var removedPrior = false
    private var appended = false

    private func throwsAwayWhatIs(at url: URL) {
        if let data = try? Data(contentsOf: url), data == prior { removedPrior = true }
    }

    private var stageFolder: URL? {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .first { $0.lastPathComponent.hasPrefix(".recortia-") && $0.hasDirectoryPath }
    }

    /// Puts a new file there, as another program's own safe save does.
    private func put(_ what: String, at url: URL) {
        let data = Self.theirs(what)
        let new = home.appending(path: "new")
        throwsAwayWhatIs(at: url)
        guard (try? data.write(to: new)) != nil, rename(new.path, url.path) == 0 else { return }
        foreign.append(data)
        noteAccess(to: url)
    }

    /// Who may use the other program's files and folders, by their number in the file system.
    private var access: [ino_t: String] = [:]

    private func noteAccess(to url: URL) {
        guard let (number, text) = Self.access(to: url) else { return }
        access[number] = text
    }

    private static func access(to url: URL) -> (number: ino_t, text: String)? {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return nil }
        var text = String(status.st_mode, radix: 8)
        if let acl = acl_get_file(url.path, ACL_TYPE_EXTENDED) {
            if let entries = acl_to_text(acl, nil) {
                text += " " + String(cString: entries)
                acl_free(entries)
            }
            acl_free(UnsafeMutableRawPointer(acl))
        }
        return (status.st_ino, text)
    }

    private func link(at url: URL) {
        let new = home.appending(path: "new link")
        throwsAwayWhatIs(at: url)
        guard symlink(victim.path, new.path) == 0 else { return }
        _ = rename(new.path, url.path)
    }

    // MARK: What must hold

    /// The snapshot of an overwrite is no more readable than the private file it replaces, and one
    /// still on its way is private.
    private func checkAccess(_ here: FileSinkAdversaryTests.Step) {
        guard volume != .withoutOwners, !hasActed else { return }
        for (path, data) in contents where data == snapshot.bytes && (save.replaces || path != Self.key(name)) {
            // Nobody else gets into a private folder.
            let file = home.appending(path: path)
            let isHidden = path.contains("/.recortia-") && Self.isPrivate(file.deletingLastPathComponent())
            if !isHidden, !Self.isPrivate(file) { problems.append("others can read \(path) at \(here)") }
        }
    }

    private func check(_ outcome: Result<URL, SinkError>) {
        let contents = contents
        let all = Set(contents.values)
        if (try? Data(contentsOf: victim)) != Self.theirs("victim") {
            problems.append("changed the file a link leads to")
        }
        for data in foreign where !all.contains(data) && !(data == Self.theirs("name") && replaceMayTakeTheName) {
            problems.append("lost \(String(decoding: data, as: UTF8.self))")
        }
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: home.path)) ?? [] {
            guard let now = Self.access(to: home.appending(path: path)), let noted = access[now.number] else {
                continue
            }
            if noted != now.text {
                problems.append("changed who may use somebody else's \(path): \(noted) to \(now.text)")
            }
        }
        let isPublished = contents[Self.key(name)]?.starts(with: snapshot.bytes) == true
        switch outcome {
        case .success(let url):
            // Only this person can change a staged file (decisions.md). Where others can, the save reads
            // it back. And once the file is out, the other program may do with it what it wants.
            let isReadBack = volume == .withoutOwners || (volume == .withoutSwap && save.replaces)
            if !(appended && !isReadBack), step != .afterSwap || !hasActed, !all.contains(snapshot.bytes) {
                problems.append("succeeded without saving")
            }
            if !hasActed || act == .retargetsTheFolderLink,
                FileManager.default.contents(atPath: url.path) != snapshot.bytes
            {
                problems.append("returned another file")
            }
            guard !hasActed else { return }
            if save.replaces, volume != .withoutOwners, !Self.isPrivate(url) {
                problems.append("more people can read the saved file than the one it replaced")
            }
            if contents.count != 2 { problems.append("left more than the saved file: \(contents.keys)") }
        case .failure(let error):
            guard hasActed else { return problems.append("failed with \(error)") }
            var named: String?
            if case .leftover(let name) = error { named = name }
            if let named, let data = contents["Captures/" + named], foreign.contains(data) {
                problems.append("named somebody else's file as its own leftover")
            }
            // What entered the stage's folder keeps it there, and the person hears of that although
            // the file itself was saved.
            let isSaved = act == .entersTheStageFolder && named != nil && isPublished
            for (path, data) in contents where data.starts(with: snapshot.bytes) || path.contains("/.recortia-") {
                // The other program put it there.
                if path.hasPrefix("aside/") || path == "second name" || foreign.contains(data) { continue }
                let path = path.dropFirst("Captures/".count)
                if isSaved, path == "shot.png" { continue }
                if let named, path == named || path.hasPrefix(named + "/") { continue }
                problems.append("failed with \(error) and left \(path) without naming it")
            }
            // Without swap the old file is gone once the new one took its name (decisions.md).
            let isReplaced = isSaved || (volume != .full && (isPublished || step == .afterPublish))
            if save.replaces, !removedPrior, !isReplaced, !all.contains(prior) {
                problems.append("failed with \(error) and lost the file that was there")
            }
        }
    }

    /// Replace was meant for whatever is at the name when the save looks there; without swap, for
    /// whatever is there when it renames (decisions.md).
    private var replaceMayTakeTheName: Bool {
        guard save.replaces, let step else { return false }
        return volume != .full
            || [.afterResolve, .afterStageCreate, .beforeStageClearACL, .afterSync, .beforePublish].contains(step)
    }

    private static func key(_ url: URL) -> String { url.pathComponents.suffix(2).joined(separator: "/") }

    /// Every file below this scene's folder, links not followed, by its path from there.
    private var contents: [String: Data] {
        var contents: [String: Data] = [:]
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: home.path)) ?? [] {
            var status = stat()
            let full = home.path + "/" + path
            guard lstat(full, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { continue }
            contents[path] = FileManager.default.contents(atPath: full) ?? Data()
        }
        return contents
    }

    private static func isPrivate(_ url: URL) -> Bool {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return true }
        guard let acl = acl_get_file(url.path, ACL_TYPE_EXTENDED) else { return status.st_mode & 0o077 == 0 }
        acl_free(UnsafeMutableRawPointer(acl))
        return false
    }

    private static func removeACL(_ url: URL) {
        guard let empty = acl_init(0) else { return }
        _ = acl_set_file(url.path, ACL_TYPE_EXTENDED, empty)
        acl_free(UnsafeMutableRawPointer(empty))
    }
}
