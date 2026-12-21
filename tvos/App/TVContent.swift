//
//  TVContent.swift
//  MeloNX tvOS
//
//  Updates, DLC, mods and cheats for a game, and the files the core reads them
//  from. The core has always supported all four; the iOS app writes these files
//  from its add-on sheets, and until now nothing on the Apple TV did, so every
//  game ran as its base version with no DLC.
//
//    games/<titleid>/updates.json   {"selected": path, "paths": [...]}       NcaExtensions
//    games/<titleid>/dlc.json       [{"path", "dlc_nca_list": [...]}]          PartitionFileSystemExtensions
//    games/<titleid>/mods.json      {"mods": [{"name","path","enabled"}]}     ModLoader
//    mods/contents/<titleid>/cheats/enabled.txt  "<BUILDID>-<<name> Cheat>"   ModLoader.EnableCheats
//
//  Paths inside the data root are stored relative to it (the core joins them to
//  AppDataManager.BaseDirPath), so they survive the container moving.
//

import Foundation

// MARK: - What a file holds

/// One content meta of a game file (Library.cs get_content_meta).
struct TVContentMeta: Decodable, Hashable {
    let titleId: String
    let applicationId: String
    let type: String            // Application, Patch, AddOnContent
    let version: String
    let versionNumber: UInt32

    enum CodingKeys: String, CodingKey {
        case titleId = "TitleId", applicationId = "ApplicationId", type = "Type"
        case version = "Version", versionNumber = "VersionNumber"
    }
}

/// An update or DLC file belonging to one game.
struct TVAddon: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let titleId: String         // the content's own id
    let baseTitleId: String     // the game's, lowercase
    let versionNumber: UInt32

    var fileName: String { url.deletingPathExtension().lastPathComponent }

    /// Switch versions count in steps of 0x10000 per release (v65536 = first update).
    var versionText: String {
        versionNumber == 0 ? "v0" : "v\(versionNumber) (\(versionNumber / 0x10000)번째 업데이트)"
    }
}

enum TVContent {
    static func meta(of url: URL) -> [TVContentMeta] {
        guard let raw = url.path.withCString({ get_content_meta($0) }) else { return [] }
        defer { free_native_string(raw) }
        let data = Data(bytes: raw, count: strlen(raw))
        return (try? JSONDecoder().decode([TVContentMeta].self, from: data)) ?? []
    }

    /// The game a content id belongs to: updates are +0x800, DLC +0x1000 + n.
    static func baseId(_ hex: String) -> String {
        guard let value = UInt64(hex, radix: 16) else { return hex.lowercased() }
        return String(format: "%016llx", value & ~UInt64(0x1FFF))
    }
}

// MARK: - Paths

enum TVGameFiles {
    static func gameDir(_ titleId: String) -> URL {
        TVPaths.root.appendingPathComponent("games", isDirectory: true)
            .appendingPathComponent(titleId.lowercased(), isDirectory: true)
    }

    /// Relative to the data root when inside it: the core prefixes BaseDirPath.
    static func stored(_ url: URL) -> String {
        let root = TVPaths.root.path.hasSuffix("/") ? TVPaths.root.path : TVPaths.root.path + "/"
        return url.path.hasPrefix(root) ? String(url.path.dropFirst(root.count)) : url.path
    }

    static func resolve(_ path: String) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path) : TVPaths.root.appendingPathComponent(path)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            DiagLog.error(.storage, "write \(url.lastPathComponent)", error: error)
        }
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

// MARK: - Updates

enum TVUpdates {
    private struct Metadata: Codable {
        var selected: String
        var paths: [String]
    }

    private static func url(_ titleId: String) -> URL {
        TVGameFiles.gameDir(titleId).appendingPathComponent("updates.json")
    }

    /// The update the game starts with, nil for the base version.
    static func selected(_ titleId: String) -> URL? {
        guard let meta = TVGameFiles.read(Metadata.self, from: url(titleId)), !meta.selected.isEmpty else { return nil }
        let file = TVGameFiles.resolve(meta.selected)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    static func select(_ update: TVAddon?, among all: [TVAddon], titleId: String) {
        let meta = Metadata(selected: update.map { TVGameFiles.stored($0.url) } ?? "",
                            paths: all.map { TVGameFiles.stored($0.url) })
        TVGameFiles.write(meta, to: url(titleId))
        DiagLog.info(.storage, "update selected: \(update.map { "v\($0.versionNumber)" } ?? "base") of \(all.count)", persist: true)
    }

    /// First visit to a game with update files: pick the newest, as a Switch would
    /// have installed it. Only when the game has no updates.json yet.
    static func selectNewestIfUnset(_ all: [TVAddon], titleId: String) {
        guard !all.isEmpty, !FileManager.default.fileExists(atPath: url(titleId).path),
              let newest = all.max(by: { $0.versionNumber < $1.versionNumber }) else { return }
        select(newest, among: all, titleId: titleId)
    }
}

// MARK: - DLC

enum TVDlc {
    private struct Nca: Codable {
        var path: String
        var titleId: UInt64
        var isEnabled: Bool
        enum CodingKeys: String, CodingKey { case path, titleId = "title_id", isEnabled = "is_enabled" }
    }

    private struct Container: Codable {
        var path: String
        var dlcNcaList: [Nca]
        enum CodingKeys: String, CodingKey { case path, dlcNcaList = "dlc_nca_list" }
    }

    private static func url(_ titleId: String) -> URL {
        TVGameFiles.gameDir(titleId).appendingPathComponent("dlc.json")
    }

    private static func load(_ titleId: String) -> [Container] {
        TVGameFiles.read([Container].self, from: url(titleId)) ?? []
    }

    /// DLC files with at least one enabled content.
    static func enabled(_ titleId: String) -> Set<String> {
        Set(load(titleId).filter { $0.dlcNcaList.contains(where: \.isEnabled) }
            .map { TVGameFiles.resolve($0.path).standardizedFileURL.path })
    }

    static func isKnown(_ titleId: String) -> Bool {
        FileManager.default.fileExists(atPath: url(titleId).path)
    }

    /// Turns one DLC file on or off. Its contents are listed by the core.
    @discardableResult
    static func set(_ dlc: TVAddon, enabled: Bool, titleId: String) -> Bool {
        var containers = load(titleId)
        let target = dlc.url.standardizedFileURL.path
        containers.removeAll { TVGameFiles.resolve($0.path).standardizedFileURL.path == target }

        if enabled {
            let ncas = Ryujinx.getDlcNcaList(titleId: titleId, path: dlc.url.path)
            guard !ncas.isEmpty else {
                DiagLog.warn(.storage, "dlc has no content for \(titleId)", detail: dlc.url.lastPathComponent)
                return false
            }
            containers.append(Container(path: TVGameFiles.stored(dlc.url),
                                        dlcNcaList: ncas.map { Nca(path: $0.fullPath, titleId: $0.titleId, isEnabled: true) }))
        }
        TVGameFiles.write(containers, to: url(titleId))
        DiagLog.info(.storage, "dlc \(enabled ? "on" : "off"): \(dlc.url.lastPathComponent)", persist: true)
        return true
    }

    /// First visit: turn on every DLC file found, as owning it on a Switch would.
    static func enableAllIfUnset(_ all: [TVAddon], titleId: String) {
        guard !all.isEmpty, !isKnown(titleId) else { return }
        for dlc in all { set(dlc, enabled: true, titleId: titleId) }
    }
}

// MARK: - Mods

struct TVMod: Identifiable, Hashable {
    var id: String { path }
    let name: String
    let path: String            // the folder holding romfs/ or exefs/, as the core compares it
    let enabled: Bool
}

enum TVMods {
    private struct Entry: Codable {
        var name: String
        var path: String
        var enabled: Bool
    }

    private struct Metadata: Codable {
        var mods: [Entry]
    }

    private static func url(_ titleId: String) -> URL {
        TVGameFiles.gameDir(titleId).appendingPathComponent("mods.json")
    }

    /// mods/contents/<titleid>, matched without regard to case like the core does.
    static func applicationDir(_ titleId: String, create: Bool = false) -> URL? {
        let contents = TVPaths.root.appendingPathComponent("mods/contents", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: contents.path)) ?? []
        if let match = names.first(where: { $0.caseInsensitiveCompare(titleId) == .orderedSame }) {
            return contents.appendingPathComponent(match, isDirectory: true)
        }
        guard create else { return nil }
        let dir = contents.appendingPathComponent(titleId.lowercased(), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func list(_ titleId: String) -> [TVMod] {
        guard let appDir = applicationDir(titleId) else { return [] }
        let saved = TVGameFiles.read(Metadata.self, from: url(titleId))?.mods ?? []
        var result: [TVMod] = []

        func walk(_ dir: URL, depth: Int) {
            guard depth < 4, let children = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
            let dirs = children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            let names = Set(dirs.map { $0.lastPathComponent.lowercased() })
            if depth > 0, names.contains("romfs") || names.contains("exefs") {
                let path = dir.path
                let enabled = saved.first(where: { $0.path == path })?.enabled ?? true
                result.append(TVMod(name: dir.lastPathComponent, path: path, enabled: enabled))
            }
            for child in dirs where !["romfs", "exefs", "cheats"].contains(child.lastPathComponent.lowercased()) {
                walk(child, depth: depth + 1)
            }
        }
        walk(appDir, depth: 0)
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func set(_ mod: TVMod, enabled: Bool, titleId: String) {
        var entries = TVGameFiles.read(Metadata.self, from: url(titleId))?.mods ?? []
        entries.removeAll { $0.path == mod.path }
        entries.append(Entry(name: mod.name, path: mod.path, enabled: enabled))
        TVGameFiles.write(Metadata(mods: entries), to: url(titleId))
        DiagLog.info(.storage, "mod \(enabled ? "on" : "off"): \(mod.name)", persist: true)
    }
}

// MARK: - Cheats

struct TVCheat: Identifiable, Hashable {
    var id: String { key }
    let name: String
    let key: String             // "<BUILDID>-<<name> Cheat>", as TamperMachine names it
    let enabled: Bool
}

enum TVCheats {
    private static func enabledFile(_ titleId: String, create: Bool) -> URL? {
        TVMods.applicationDir(titleId, create: create)?.appendingPathComponent("cheats/enabled.txt")
    }

    /// Every cheat in cheats/<BUILDID>.txt files under the game's mod folder, named
    /// the way ModLoader.GetCheatsInFile names them.
    static func list(_ titleId: String) -> [TVCheat] {
        guard let appDir = TVMods.applicationDir(titleId) else { return [] }
        var files: [URL] = []
        if let walker = FileManager.default.enumerator(at: appDir, includingPropertiesForKeys: nil) {
            for case let file as URL in walker
            where file.pathExtension.lowercased() == "txt"
                && file.deletingLastPathComponent().lastPathComponent.lowercased() == "cheats" {
                let id = file.deletingPathExtension().lastPathComponent
                if id.count == 16, UInt64(id, radix: 16) != nil { files.append(file) }
            }
        }

        let enabledKeys: Set<String>? = enabledFile(titleId, create: false)
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            .map { Set($0.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }) }

        var result: [TVCheat] = []
        for file in files.sorted(by: { $0.path < $1.path }) {
            let buildId = String(file.deletingPathExtension().lastPathComponent.prefix(16)).uppercased()
            for name in names(in: file) {
                let key = "\(buildId)-<\(name) Cheat>"
                // No enabled.txt: the core enables every cheat
                result.append(TVCheat(name: name, key: key, enabled: enabledKeys?.contains(key) ?? true))
            }
        }
        return result
    }

    private static func names(in file: URL) -> [String] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        var names: [String] = []
        var current = "<default>"
        var instructions = 0
        for raw in text.components(separatedBy: .newlines) {
            var line = raw
            if let cut = ["//", "#", ";"].compactMap({ line.range(of: $0)?.lowerBound }).min() {
                line = String(line[..<cut])
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("\u{FEFF}") { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
            if line.isEmpty || (line.count >= 2 && line.hasPrefix("{") && line.hasSuffix("}")) { continue }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]"), line.count >= 3 else { return [] }   // the core skips the file
                if instructions > 0 { names.append(current) }
                current = String(line.dropFirst().dropLast())
                instructions = 0
            } else {
                instructions += 1
            }
        }
        if instructions > 0 { names.append(current) }
        return names
    }

    static func set(_ cheat: TVCheat, enabled: Bool, in all: [TVCheat], titleId: String) {
        guard let file = enabledFile(titleId, create: true) else { return }
        var keys = Set(all.filter(\.enabled).map(\.key))
        if enabled { keys.insert(cheat.key) } else { keys.remove(cheat.key) }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (keys.sorted().joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
            DiagLog.info(.storage, "cheat \(enabled ? "on" : "off"): \(cheat.name)", persist: true)
        } catch {
            DiagLog.error(.storage, "write enabled.txt", error: error)
        }
    }
}

// MARK: - Per-game settings

/// Settings for one game, used instead of the global ones when present.
final class TVGameSettings {
    static let shared = TVGameSettings()
    private static let key = "tvGameSettings.v1"

    private var store: [String: Data]

    private init() {
        store = (UserDefaults.standard.dictionary(forKey: Self.key) as? [String: Data]) ?? [:]
    }

    func values(for titleId: String) -> TVSettingsValues? {
        guard let data = store[titleId.lowercased()] else { return nil }
        return try? JSONDecoder().decode(TVSettingsValues.self, from: data)
    }

    func set(_ values: TVSettingsValues?, for titleId: String) {
        store[titleId.lowercased()] = values.flatMap { try? JSONEncoder().encode($0) }
        UserDefaults.standard.set(store, forKey: Self.key)
    }
}

// MARK: - Save backups

/// Copies of the saves and profiles, in backups/<date>. The data root is in
/// Library/Caches, which tvOS may empty when storage runs low; a backup there is
/// not safe from that, but it is one copy away (Argo) from somewhere that is, and it
/// protects against a corrupted save. On APFS the copies are clones and cost
/// almost no space until the saves change.
enum TVBackup {
    static var folder: URL { TVPaths.root.appendingPathComponent("backups", isDirectory: true) }
    static let keep = 10

    /// What a backup holds, relative to the data root.
    private static let items = ["bis/user/save", "bis/system/save", "system/Profiles.json"]

    struct Entry: Identifiable, Hashable {
        var id: URL { url }
        let url: URL
        let date: Date
        let reason: String
    }

    static func list() -> [Entry] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return dirs.map { dir -> Entry in
            let date = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let reason = (try? String(contentsOf: dir.appendingPathComponent("reason.txt"), encoding: .utf8)) ?? ""
            return Entry(url: dir, date: date, reason: reason)
        }
        .sorted { $0.date > $1.date }
    }

    @discardableResult
    static func backup(reason: String) -> Bool {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let target = folder.appendingPathComponent(formatter.string(from: Date()), isDirectory: true)
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            var copied = 0
            for item in items {
                let source = TVPaths.root.appendingPathComponent(item)
                guard fm.fileExists(atPath: source.path) else { continue }
                let destination = target.appendingPathComponent(item)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: destination)
                copied += 1
            }
            try reason.write(to: target.appendingPathComponent("reason.txt"), atomically: true, encoding: .utf8)
            DiagLog.info(.storage, "save backup: \(target.lastPathComponent), \(copied) items (\(reason))", persist: true)
            prune()
            return true
        } catch {
            try? fm.removeItem(at: target)
            DiagLog.error(.storage, "save backup", error: error)
            return false
        }
    }

    /// Puts a backup back. The current saves are backed up first.
    @discardableResult
    static func restore(_ entry: Entry) -> Bool {
        let fm = FileManager.default
        backup(reason: "복원 전 자동 백업")
        do {
            for item in items {
                let source = entry.url.appendingPathComponent(item)
                guard fm.fileExists(atPath: source.path) else { continue }
                let destination = TVPaths.root.appendingPathComponent(item)
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: destination)
            }
            DiagLog.info(.storage, "save restore: \(entry.url.lastPathComponent)", persist: true)
            return true
        } catch {
            DiagLog.error(.storage, "save restore", error: error)
            return false
        }
    }

    private static func prune() {
        for old in list().dropFirst(keep) {
            try? FileManager.default.removeItem(at: old.url)
        }
    }
}
