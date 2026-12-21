//
//  TVEmulator.swift
//  MeloNX tvOS
//
//  Game list, launch gate, and the emulation thread.
//
//  Mirrors RyujinxController.startGame (Core/RyujinxController.swift) without the
//  iOS-only parts: no RamDonor (raised jetsam limit instead), no per-game settings
//  UI, no AirPlay, no touch. Settings are the MeloNX defaults (Options.swift).
//

import Foundation
import Combine
import UIKit

enum TVLaunchBlock: Error, Equatable {
    case noJIT
    case noGamepad
    case noKeys
    case noFirmware
    case alreadyRunning

    var title: String {
        switch self {
        case .noJIT: return "JIT를 사용할 수 없습니다"
        case .noGamepad: return "게임패드를 연결하세요"
        case .noKeys: return "prod.keys가 없습니다"
        case .noFirmware: return "펌웨어가 설치되지 않았습니다"
        case .alreadyRunning: return "이미 실행 중입니다"
        }
    }

    var message: String {
        switch self {
        case .noJIT:
            return "TrollStore 앱 목록에서 MeloNX를 고른 뒤 \"Open with JIT\"로 실행하세요.\n(홈 화면의 \"JIT 켜기\" 버튼은 TrollStore에 같은 요청을 보냅니다.)"
        case .noGamepad:
            return "확장 게임패드(8BitDo, Xbox, DualSense 등)가 연결되어야 게임을 시작합니다. Siri Remote로는 플레이할 수 없습니다.\n설정 → 리모컨 및 기기 → 블루투스에서 연결하세요."
        case .noKeys:
            return "본인 기기에서 추출한 prod.keys를 다음 폴더에 넣고 새로고침하세요.\n\(TVPaths.keys.path)"
        case .noFirmware:
            return "게임은 펌웨어의 시스템 폰트·시간대 데이터가 있어야 시작됩니다(없으면 앱이 종료됩니다).\n본인 기기에서 덤프한 펌웨어 .zip을 \(TVPaths.firmware.path)에 넣고 홈 화면의 \"펌웨어 설치\"를 누르세요."
        case .alreadyRunning:
            return "실행 중인 게임을 먼저 종료하세요."
        }
    }
}

final class TVEmulator: ObservableObject {
    static let shared = TVEmulator()

    enum State: Equatable {
        case idle
        case running(GameInfo)
        case finished(GameInfo, code: Int)
    }

    @Published private(set) var games: [GameInfo] = []
    /// Files that look like games but cannot be loaded (shown in the library).
    @Published private(set) var unsupportedGames: [String] = []
    @Published private(set) var state: State = .idle
    @Published private(set) var firmwareVersion: String = ""
    @Published private(set) var loading = false
    /// Checked once per refresh, not on every render of the home screen: the JIT
    /// probe maps and reprotects a page, and the firmware search walks every input
    /// folder, which SwiftUI repeated on each focus move.
    @Published private(set) var jitAvailable = false
    @Published private(set) var firmwareZip: URL?
    /// Update and DLC files found among the game files, by the game's title id
    /// (lowercase). They are not games of their own.
    @Published private(set) var updates: [String: [TVAddon]] = [:]
    @Published private(set) var dlcs: [String: [TVAddon]] = [:]
    /// The running game has opened its amiibo reader (TVAmiibo).
    @Published private(set) var amiiboWaiting = false
    /// Under ~300 MB left the game is close to being closed by tvOS: the game
    /// screen shows a "save now" hint (TVEmulationViewController).
    @Published private(set) var lowMemory = false
    /// Set when a quit did not finish in time (the core's teardown can hang); the
    /// emulation screen then offers to close the app instead of sitting on black.
    @Published private(set) var stopStuck = false
    /// A quit is in progress: the core is tearing down, so no pause/resume calls.
    private(set) var stopRequested = false
    static let lowMemoryMB = 300

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    private var threadActive = false
    private var sessionID = 0
    private var memoryWatch: DispatchSourceTimer?

    /// RunningBoard may lower the limit again while the game runs; put it back.
    private func startMemoryWatch() {
        memoryWatch?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)   // RunningBoard can lower the limit at any time; keep the window short
        var ticks = 0
        timer.setEventHandler {
            TVMemory.raiseJetsamLimit("watch")
            ticks += 1
            // The game opened its amiibo reader: the game screen shows how to place one
            let amiibo = TVAmiibo.waitingDevice != nil
            if amiibo != self.amiiboWaiting {
                self.amiiboWaiting = amiibo
                TVLog.write("amiibo reader \(amiibo ? "waiting" : "closed")")
            }
            // Every 60 s: a game killed by jetsam leaves no crash line, so the
            // last of these shows how close it was.
            let available = TVMemory.availableMB
            if ticks % 60 == 0 {
                // footprint = everything charged to the app; Metal = GPU share of it
                TVLog.write("mem: available \(available) MB, footprint \(TVMemory.footprintMB) MB, Metal \(TVMemory.metalMB) MB; \(TVMemory.ledgerSummary)")
            }
            // The full memory map walk (thousands of regions) only when memory runs low
            if available < Self.lowMemoryMB && !self.lowMemory {
                DispatchQueue.global(qos: .utility).async { TVLog.write(TVMemory.regionSummary()) }
            }
            // tvOS sends no system memory-pressure event while we are under our own
            // raised limit, so the GPU caches were never trimmed (log: GPU memory
            // +375 MB in 90 s, no trim). Report it ourselves; the core throttles
            // trims to one per 2 s and only evicts textures not in use.
            if available < 700 {
                report_memory_pressure(available < 400 ? 1 : 0)
            }
            let low = available < Self.lowMemoryMB
            if low != self.lowMemory {
                self.lowMemory = low
                TVLog.write(low ? "low memory warning shown (\(available) MB)" : "low memory warning cleared")
            }
        }
        timer.resume()
        memoryWatch = timer
    }

    private init() {}

    // MARK: Library

    func refresh() {
        // The library stays under a running game and still gets didBecomeActive
        // (screensaver, Home): reloading the key set and parsing every game through
        // the core while it emulates raced the running game and stalled the resume
        // (12/19 log: 10 rescans during play, some twice in a second).
        guard !threadActive else { return }

        loading = true
        jitAvailable = TVJIT.isAvailable
        TVPaths.importKeys()
        Ryujinx.reloadKeySet()
        firmwareVersion = Ryujinx.installedFirmwareVersion

        // Kept to two plain calls: Swift 6.3 crashed type-checking this closure
        // when it did the work inline.
        DispatchQueue.global(qos: .userInitiated).async {
            let found = Self.scanLibrary()
            DispatchQueue.main.async { self.show(found) }
        }
    }

    /// Game files in roms/ (or anywhere else in the input folders). Only container formats:
    /// loose .nca files also exist inside the emulator's own bis/ folder.
    /// Game files the core cannot open, so they do not just silently go missing:
    /// compressed dumps (.nsz/.xcz) and split dumps (a folder named *.nsp/*.xci
    /// holding 00, 01, ... parts, as made for FAT32 cards).
    private static func scanUnsupported() -> [String] {
        let compressed: Set<String> = ["nsz", "xcz"]
        var result: [String] = []
        for dir in TVPaths.inputDirs {
            guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                         options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in e {
                let ext = url.pathExtension.lowercased()
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if isDir {
                    if ["nsp", "xci"].contains(ext) {
                        result.append("\(url.lastPathComponent) — 분할 덤프 폴더(00, 01…): 하나의 파일로 합쳐야 합니다")
                        e.skipDescendants()
                    } else if ["bis", "sdcard", "system", "Logs", "swap", "games", "mods"].contains(url.lastPathComponent) {
                        e.skipDescendants()
                    }
                } else if compressed.contains(ext) {
                    result.append("\(url.lastPathComponent) — 압축 형식(.\(ext)): .\(ext == "nsz" ? "nsp" : "xci")로 풀어야 합니다")
                }
            }
        }
        if !result.isEmpty { DiagLog.warn(.storage, "unsupported game files", detail: result.joined(separator: "; ")) }
        return result
    }

    /// Parsed game info and content meta by path + size + modification time:
    /// both open and decrypt the file through the core, and the library refreshes on
    /// every return to the app. Touched only from scan(), one background queue at a time.
    nonisolated(unsafe) private static var infoCache: [String: GameInfo] = [:]
    nonisolated(unsafe) private static var metaCache: [String: [TVContentMeta]] = [:]

    struct ScanResult {
        var games: [GameInfo] = []
        var updates: [String: [TVAddon]] = [:]
        var dlcs: [String: [TVAddon]] = [:]
        var unsupported: [String] = []
        var firmwareZip: URL?
    }

    /// Everything the library shows, gathered off the main thread.
    private static func scanLibrary() -> ScanResult {
        var found = scan()
        found.unsupported = scanUnsupported()
        found.firmwareZip = TVPaths.firmwareCandidate
        // A game seen with its update or DLC files for the first time starts with
        // the newest update and all DLC, as a Switch with them installed.
        for game in found.games {
            let id = game.titleId.lowercased()
            TVUpdates.selectNewestIfUnset(found.updates[id] ?? [], titleId: id)
            TVDlc.enableAllIfUnset(found.dlcs[id] ?? [], titleId: id)
        }
        return found
    }

    private func show(_ found: ScanResult) {
        games = found.games
        updates = found.updates
        dlcs = found.dlcs
        unsupportedGames = found.unsupported
        firmwareZip = found.firmwareZip
        loading = false
    }

    private static func scan() -> ScanResult {
        let exts: Set<String> = ["nsp", "xci", "nro"]
        let files = TVPaths.find(in: TVPaths.inputDirs) { exts.contains($0.pathExtension.lowercased()) }
        var result = ScanResult()
        var infos: [String: GameInfo] = [:]
        var metas: [String: [TVContentMeta]] = [:]
        var parsed = 0
        for url in files {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let key = "\(url.path)|\(values?.fileSize ?? -1)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"

            // Updates and DLC are not games: they go on their game's page
            if url.pathExtension.lowercased() != "nro" {
                let meta = metaCache[key] ?? TVContent.meta(of: url)
                metas[key] = meta
                if !meta.isEmpty, !meta.contains(where: { $0.type == "Application" }) {
                    for content in meta {
                        let base = TVContent.baseId(content.applicationId)
                        let addon = TVAddon(url: url, titleId: content.titleId, baseTitleId: base, versionNumber: content.versionNumber)
                        if content.type == "Patch" {
                            result.updates[base, default: []].append(addon)
                        } else if content.type == "AddOnContent", !(result.dlcs[base]?.contains { $0.url == url } ?? false) {
                            result.dlcs[base, default: []].append(addon)
                        }
                    }
                    continue
                }
            }

            if let known = infoCache[key] {
                infos[key] = known
                result.games.append(known)
                continue
            }
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            let info = Ryujinx.getGameInfo(arg0: handle.fileDescriptor, arg1: url.pathExtension as NSString, path: url)
            infos[key] = info
            result.games.append(info)
            parsed += 1
        }
        infoCache = infos
        metaCache = metas
        TVLog.write("scan: \(result.games.count) game(s), \(result.updates.values.reduce(0) { $0 + $1.count }) update(s), \(result.dlcs.values.reduce(0) { $0 + $1.count }) DLC file(s), \(parsed) parsed")
        result.games.sort { $0.titleName.localizedCaseInsensitiveCompare($1.titleName) == .orderedAscending }
        for id in result.updates.keys { result.updates[id]?.sort { $0.versionNumber > $1.versionNumber } }
        for id in result.dlcs.keys { result.dlcs[id]?.sort { $0.fileName < $1.fileName } }
        return result
    }

    private static func scanUnsupported() -> [String] {
        let compressed: Set<String> = ["nsz", "xcz"]
        var result: [String] = []
        for dir in TVPaths.inputDirs {
            guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                         options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in e {
                let ext = url.pathExtension.lowercased()
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if isDir {
                    if ["nsp", "xci"].contains(ext) {
                        result.append("\(url.lastPathComponent) — 분할 덤프 폴더(00, 01…): 하나의 파일로 합쳐야 합니다")
                        e.skipDescendants()
                    } else if ["bis", "sdcard", "system", "Logs", "swap", "games", "mods"].contains(url.lastPathComponent) {
                        e.skipDescendants()
                    }
                } else if compressed.contains(ext) {
                    result.append("\(url.lastPathComponent) — 압축 형식(.\(ext)): .\(ext == "nsz" ? "nsp" : "xci")로 풀어야 합니다")
                }
            }
        }
        if !result.isEmpty { DiagLog.warn(.storage, "unsupported game files", detail: result.joined(separator: "; ")) }
        return result
    }

    /// Parsed game info by path + size + modification time: getGameInfo opens and
    /// decrypts each file through the core, and the library refreshes on every
    /// return to the app. Touched only from scan(), on one background queue at a time.
    nonisolated(unsafe) private static var infoCache: [String: GameInfo] = [:]

    private static func scan() -> [GameInfo] {
        let exts: Set<String> = ["nsp", "xci", "nro"]
        let files = TVPaths.find(in: TVPaths.inputDirs) { exts.contains($0.pathExtension.lowercased()) }
        var result: [GameInfo] = []
        var cache: [String: GameInfo] = [:]
        var parsed = 0
        for url in files {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let key = "\(url.path)|\(values?.fileSize ?? -1)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            if let known = infoCache[key] {
                cache[key] = known
                result.append(known)
                continue
            }
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            let info = Ryujinx.getGameInfo(arg0: handle.fileDescriptor, arg1: url.pathExtension as NSString, path: url)
            cache[key] = info
            result.append(info)
            parsed += 1
        }
        infoCache = cache
        TVLog.write("scan: \(result.count) game(s), \(parsed) parsed")
        return result.sorted { $0.titleName.localizedCaseInsensitiveCompare($1.titleName) == .orderedAscending }
    }

    // MARK: Firmware

    func installFirmware(from url: URL, completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: String?
            do {
                try Ryujinx.installFirmware(at: url.path)
            } catch FirmwareInstallationError.failedInstall(let message) {
                failure = message
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async {
                self.firmwareVersion = Ryujinx.installedFirmwareVersion
                completion(failure)
            }
        }
    }

    // MARK: Launch

    /// Why a game cannot start right now, or nil when it can.
    func launchBlock() -> TVLaunchBlock? {
        if threadActive || isRunning { return .alreadyRunning }
        if !TVJIT.isAvailable { jitAvailable = false; return .noJIT }
        if !TVControllers.shared.hasGamepad { return .noGamepad }
        if !TVPaths.hasProdKeys { return .noKeys }
        if firmwareVersion.isEmpty { return .noFirmware }
        return nil
    }

    /// Starts the emulation thread. The caller must already have handed the
    /// CAMetalLayer to the core (TVEmulationViewController does that first).
    /// A fresh process has ~5,470 MB available. Starts below this followed a
    /// previous game in the same run and died while loading (12/19 log: 3,435 and
    /// 3,756 MB, no crash line: jetsam).
    static let lowStartMB = 3_900

    /// Memory left by the previous game: the start screen offers to close the app.
    var startMemoryLow: Bool { TVMemory.availableMB < Self.lowStartMB }

    func start(_ game: GameInfo) throws {
        if let block = launchBlock() { throw block }

        var options = Options(inputPath: game.fileURL.path)
        // The game's own settings when it has them, else the settings screen's
        let values = TVSettings.shared.effective(for: game.titleId)
        TVSettings.shared.active = values
        TVSettings.shared.apply(to: &options, values: values)
        let ownSettings = TVGameSettings.shared.values(for: game.titleId) != nil
        options.memoryEnt = TVMemory.hasIncreasedLimitEntitlement
        options.resolveMultiplayerLanInterface()

        TVControllers.shared.attachAll()
        TVMemory.raiseJetsamLimit("game start")
        startMemoryWatch()
        let update = TVUpdates.selected(game.titleId).map { $0.lastPathComponent } ?? "none"
        TVLog.write("start \(game.titleName) [\(game.titleId)] \(game.fileURL.lastPathComponent); update \(update), DLC \(TVDlc.enabled(game.titleId).count), \(ownSettings ? "own" : "global") settings, scale \(values.resScale)x; pads: \(TVControllers.shared.summary); available \(TVMemory.availableMB) MB")

        threadActive = true
        sessionID += 1
        state = .running(game)
        UIApplication.shared.isIdleTimerDisabled = true

        Thread.detachNewThread {
            Thread.current.name = "MeloNX emulation"
            // Highest QoS so the emulator gets the A15's performance cores first
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
            let code = Ryujinx.mainRyu(options)
            TVLog.write("emulation ended with code \(code); available \(TVMemory.availableMB) MB, footprint \(TVMemory.footprintMB) MB, Metal \(TVMemory.metalMB) MB")
            // What the game left behind once the core has let go of it
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                TVLog.write("after game: available \(TVMemory.availableMB) MB, footprint \(TVMemory.footprintMB) MB, Metal \(TVMemory.metalMB) MB; \(TVMemory.ledgerSummary)")
            }

            DispatchQueue.main.async {
                self.memoryWatch?.cancel()
                self.memoryWatch = nil
                self.lowMemory = false
                self.amiiboWaiting = false
                TVSettings.shared.active = nil
                if TVSettings.shared.values.autoBackup {
                    let title = game.titleName
                    DispatchQueue.global(qos: .utility).async { TVBackup.backup(reason: "게임 종료: \(title)") }
                }
                self.threadActive = false
                self.stopStuck = false
                self.stopRequested = false
                TVControllers.shared.detachAll()
                UIApplication.shared.isIdleTimerDisabled = false
                self.state = .finished(game, code: code)
            }
        }
    }

    func setPaused(_ paused: Bool) {
        guard isRunning, !stopRequested else { return }
        Ryujinx.togglePauseEmulation(paused)
    }

    func stop() {
        guard isRunning else { return }
        stopRequested = true
        TVLog.write("stop requested")
        Ryujinx.stopEmulation()
        let session = sessionID
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.threadActive, self.sessionID == session else { return }
            TVLog.write("emulation did not end 15 s after stop")
            self.stopStuck = true
        }
    }

    func acknowledgeFinished() {
        if case .finished = state { state = .idle }
    }
}
