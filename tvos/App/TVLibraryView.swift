//
//  TVLibraryView.swift
//  MeloNX tvOS
//
//  Home screen: the games over a backdrop taken from the one in focus, the
//  status of everything a launch needs, and the game page (updates, DLC, mods,
//  cheats, the game's own settings). Glass panels (TVGlass.swift), sized for a
//  55" TV seen from about 3 m.
//

import SwiftUI
import UIKit

/// Top tabs, as in the iOS app (Games / Settings).
struct TVHomeView: View {
    let launch: (GameInfo) -> Void

    var body: some View {
        TabView {
            NavigationStack {
                TVLibraryView(launch: launch)
            }
            .tabItem { Label("게임", systemImage: "gamecontroller") }
            TVSettingsView()
                .tabItem { Label("설정", systemImage: "gearshape") }
        }
    }
}

struct TVLibraryView: View {
    @ObservedObject private var emulator = TVEmulator.shared
    @ObservedObject private var controllers = TVControllers.shared

    /// Presents the game full screen (TVRootViewController supplies it).
    let launch: (GameInfo) -> Void

    @State private var notice: TVNotice?
    @State private var installingFirmware = false
    @State private var backdrop: GameInfo?
    @FocusState private var focusedGame: URL?

    private let columns = [GridItem(.adaptive(minimum: 320, maximum: 340), spacing: 60)]

    var body: some View {
        ZStack {
            TVAmbientBackdrop(image: backdrop.flatMap(TVIconCache.icon(for:)))
            ScrollView {
                VStack(alignment: .leading, spacing: 44) {
                    header
                    status
                    if emulator.games.isEmpty {
                        emptyState
                    } else {
                        games
                    }
                    actions
                    if !emulator.unsupportedGames.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("열 수 없는 게임 파일").font(.headline)
                            ForEach(emulator.unsupportedGames, id: \.self) { Text($0) }
                        }
                        .font(.callout)
                        .foregroundColor(.white.opacity(0.7))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .glassPanel()
                    }
                    Text(TVPaths.root.path)
                        .font(.caption.monospaced())
                        .foregroundColor(.white.opacity(0.45))
                }
                .padding(.horizontal, 90)
                .padding(.vertical, 50)
            }
        }
        .navigationDestination(for: GameInfo.self) { game in
            TVGameDetailView(game: game, launch: launch)
        }
        .onAppear {
            emulator.refresh()
            if backdrop == nil { backdrop = emulator.games.first }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            emulator.refresh()      // JIT may have been turned on by TrollStore meanwhile
        }
        .onChange(of: focusedGame) { url in
            if let url, let game = emulator.games.first(where: { $0.fileURL == url }) { backdrop = game }
        }
        .onChange(of: emulator.games) { games in
            if backdrop == nil || !games.contains(where: { $0.fileURL == backdrop?.fileURL }) { backdrop = games.first }
        }
        .alert(item: $notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("확인")))
        }
    }

    // MARK: Sections

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 18) {
            Text("MeloNX").font(.system(size: 80, weight: .heavy, design: .rounded))
            Text("for Apple TV").font(.title2.weight(.medium)).foregroundColor(.white.opacity(0.7))
            Spacer()
            Text(appVersion).font(.headline).foregroundColor(.white.opacity(0.6))
        }
    }

    private var status: some View {
        HStack(spacing: 20) {
            TVGlassPill(label: "JIT", value: emulator.jitAvailable ? "사용 가능" : "없음", ok: emulator.jitAvailable)
            TVGlassPill(label: "게임패드", value: controllers.summary, ok: controllers.hasGamepad)
            TVGlassPill(label: "prod.keys", value: TVPaths.hasProdKeys ? "있음" : "없음", ok: TVPaths.hasProdKeys)
            TVGlassPill(label: "펌웨어", value: emulator.firmwareVersion.isEmpty ? "미설치" : emulator.firmwareVersion,
                        ok: !emulator.firmwareVersion.isEmpty, optional: true)
            TVGlassPill(label: "메모리", value: memoryText, ok: TVMemory.raisedLimit, optional: true)
        }
    }

    private var games: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .firstTextBaseline) {
                Text("게임").font(.title2.bold())
                Text("\(emulator.games.count)").font(.title3).foregroundColor(.white.opacity(0.6))
                Spacer()
                Text("길게 누르면 바로 플레이").font(.callout).foregroundColor(.white.opacity(0.5))
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 64) {
                ForEach(emulator.games) { game in
                    NavigationLink(value: game) {
                        TVGameCard(game: game, badges: badges(for: game))
                    }
                    .buttonStyle(.card)
                    .focused($focusedGame, equals: game.fileURL)
                    .contextMenu {
                        Button { start(game) } label: { Label("바로 플레이", systemImage: "play.fill") }
                    }
                }
            }
            .focusSection()
        }
    }

    private var actions: some View {
        HStack(spacing: 24) {
            Button {
                emulator.refresh()
            } label: {
                Label("새로고침", systemImage: "arrow.clockwise")
            }
            .buttonStyle(TVGlassRowStyle())
            .frame(width: 300)
            if !emulator.jitAvailable {
                Button {
                    TVJIT.request(automatic: false) { ok in
                        if !ok {
                            notice = TVNotice(title: "JIT를 켜지 못했습니다",
                                              message: "이 TrollStore는 앱 안에서의 JIT 요청을 받지 않습니다.\nMeloNX를 종료한 뒤 TrollStore 앱 목록에서 MeloNX → \"Open with JIT\"로 실행하세요.")
                        }
                    }
                } label: {
                    Label("JIT 켜기 (TrollStore)", systemImage: "bolt.fill")
                }
                .buttonStyle(TVGlassRowStyle())
                .frame(width: 520)
            }
            if let firmware = emulator.firmwareZip,
               emulator.firmwareVersion.isEmpty || installingFirmware || !FirmwareRecord.isInstalled(firmware) {
                // Offered when nothing is installed, or for a .zip other than the one
                // already installed from (a newer firmware to update to)
                Button {
                    install(firmware)
                } label: {
                    Label(installingFirmware ? "펌웨어 설치 중…"
                          : (emulator.firmwareVersion.isEmpty ? "펌웨어 설치: " : "펌웨어 재설치/업데이트: ") + firmware.lastPathComponent,
                          systemImage: "square.and.arrow.down")
                        .lineLimit(1)
                }
                .buttonStyle(TVGlassRowStyle())
                .disabled(installingFirmware)
            }
            Spacer()
        }
        .focusSection()
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(emulator.loading ? "게임을 찾는 중…" : "게임이 없습니다")
                .font(.title2.bold())
            Group {
                Text("파일 브라우저로 아래 폴더에 복사한 뒤 새로고침을 누르세요.")
                Text("게임·업데이트·DLC .nsp .xci .nro → \(TVPaths.roms.path)")
                Text("prod.keys, title.keys → \(TVPaths.keys.path)")
                Text("펌웨어 .zip → \(TVPaths.firmware.path)")
                Text("로그: \(TVPaths.logs.path)")
            }
            .font(.title3)
            .foregroundColor(.white.opacity(0.7))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel()
    }

    // MARK: Actions

    private func badges(for game: GameInfo) -> [String] {
        let id = game.titleId.lowercased()
        var badges: [String] = []
        if !(emulator.updates[id] ?? []).isEmpty { badges.append("업데이트") }
        if let count = emulator.dlcs[id]?.count, count > 0 { badges.append("DLC \(count)") }
        if TVGameSettings.shared.values(for: id) != nil { badges.append("개별 설정") }
        return badges
    }

    private func start(_ game: GameInfo) {
        if let block = emulator.launchBlock() {
            notice = TVNotice(title: block.title, message: block.message)
            return
        }
        launch(game)
    }

    private func install(_ url: URL) {
        installingFirmware = true
        emulator.installFirmware(from: url) { error in
            installingFirmware = false
            if let error {
                notice = TVNotice(title: "펌웨어 설치 실패", message: error)
            } else {
                FirmwareRecord.remember(url)
                notice = TVNotice(title: "펌웨어 설치 완료", message: emulator.firmwareVersion)
            }
        }
    }

    private var memoryText: String {
        let limit = TVMemory.raisedLimit ? "\(TVMemory.requestedLimitMB) MB 한도" : "기본 한도"
        return "\(limit) · RAM \(TVMemory.physicalMB) MB"
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "v\(short) (\(build))"
    }
}

struct TVNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

private struct TVGameCard: View {
    let game: GameInfo
    let badges: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let icon = TVIconCache.icon(for: game) {
                    Image(uiImage: icon).resizable().aspectRatio(1, contentMode: .fill)
                } else {
                    ZStack {
                        LinearGradient(colors: [.white.opacity(0.18), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom)
                        Image(systemName: "gamecontroller.fill").font(.system(size: 90)).foregroundColor(.white.opacity(0.6))
                    }
                }
            }
            .frame(width: 320, height: 320)
            .clipped()

            VStack(alignment: .leading, spacing: 8) {
                Text(game.titleName.isEmpty ? game.fileURL.deletingPathExtension().lastPathComponent : game.titleName)
                    .font(.headline)
                    .lineLimit(2)
                    .frame(height: 60, alignment: .topLeading)
                HStack(spacing: 8) {
                    Text(game.version.isEmpty ? "v?" : "v\(game.version)")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.65))
                    ForEach(badges, id: \.self) { badge in
                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(TVGlassStyle.accent.opacity(0.35)))
                    }
                }
                .lineLimit(1)
            }
            .padding(18)
            .frame(width: 320, alignment: .leading)
            .background(.ultraThinMaterial)
        }
    }
}

// MARK: - Game page

struct TVGameDetailView: View {
    let game: GameInfo
    let launch: (GameInfo) -> Void

    @ObservedObject private var emulator = TVEmulator.shared
    @State private var selectedUpdate: URL?
    @State private var enabledDlc: Set<String> = []
    @State private var mods: [TVMod] = []
    @State private var cheats: [TVCheat] = []
    @State private var ownSettings = false
    @State private var notice: TVNotice?
    @FocusState private var playFocused: Bool

    private var titleId: String { game.titleId.lowercased() }
    private var updates: [TVAddon] { emulator.updates[titleId] ?? [] }
    private var dlcs: [TVAddon] { emulator.dlcs[titleId] ?? [] }
    private var title: String { game.titleName.isEmpty ? game.fileURL.deletingPathExtension().lastPathComponent : game.titleName }

    var body: some View {
        ZStack {
            TVAmbientBackdrop(image: TVIconCache.icon(for: game))
            // The cover and Play stay put; only the sections scroll. Each side is a
            // focus section: Play sits lower than the first row on the right, so
            // without them left/right found nothing and focus never left Play.
            HStack(alignment: .top, spacing: 40) {
                summary
                    .frame(maxHeight: .infinity, alignment: .top)
                    .focusSection()
                ScrollView {
                    VStack(alignment: .leading, spacing: 40) {
                        updateSection
                        dlcSection
                        modSection
                        cheatSection
                        infoSection         // not focusable, so not last: the page could not scroll to it
                        settingsSection
                    }
                    .padding(.horizontal, 30)   // room for the focused row's scale and shadow
                    .padding(.vertical, 60)
                }
                .focusSection()
            }
            .padding(.leading, 90)
            .padding(.trailing, 60)
            .ignoresSafeArea()
        }
        .toolbar(.hidden, for: .tabBar)
        .onAppear {
            reload()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { playFocused = true }
        }
        .alert(item: $notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("확인")))
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 26) {
            Group {
                if let icon = TVIconCache.icon(for: game) {
                    Image(uiImage: icon).resizable().aspectRatio(1, contentMode: .fill)
                } else {
                    Image(systemName: "gamecontroller.fill").font(.system(size: 120))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.ultraThinMaterial)
                }
            }
            .frame(width: 440, height: 440)
            .clipShape(RoundedRectangle(cornerRadius: 36, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 36, style: .continuous).strokeBorder(TVGlassStyle.rim, lineWidth: 2))
            .shadow(color: .black.opacity(0.5), radius: 40, y: 20)

            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.title.bold()).lineLimit(3).minimumScaleFactor(0.7)
                if !game.developer.isEmpty {
                    Text(game.developer).font(.title3).lineLimit(1).minimumScaleFactor(0.7).foregroundColor(.white.opacity(0.7))
                }
                Text(versionLine).font(.callout).foregroundColor(.white.opacity(0.6))
            }

            Button {
                play()
            } label: {
                Label("플레이", systemImage: "play.fill")
            }
            .buttonStyle(TVGlassProminentStyle())
            .focused($playFocused)
        }
        .padding(.top, 60)
        .frame(width: 460, alignment: .leading)
    }

    /// By path: a URL found by the folder scan and one rebuilt from updates.json
    /// name the same file but are not equal, so no update ever showed as chosen.
    private func isSelected(_ update: TVAddon) -> Bool {
        selectedUpdate?.standardizedFileURL.path == update.url.standardizedFileURL.path
    }

    private var versionLine: String {
        if let selected = updates.first(where: isSelected) {
            return "업데이트 적용 · \(selected.versionText)"
        }
        return game.version.isEmpty ? "기본 버전" : "기본 버전 · v\(game.version)"
    }

    // MARK: Sections

    private var updateSection: some View {
        TVGlassSection(title: "업데이트",
                       footer: updates.isEmpty ? "업데이트 .nsp 파일을 게임 폴더(\(TVPaths.roms.lastPathComponent))에 넣고 새로고침하면 여기에 나타납니다." : "게임을 시작할 때 적용됩니다.") {
            choiceRow("기본 버전 (업데이트 없음)", selected: selectedUpdate == nil) { selectUpdate(nil) }
            ForEach(updates) { update in
                choiceRow("\(update.versionText) · \(update.fileName)", selected: isSelected(update)) { selectUpdate(update) }
            }
        }
    }

    private var dlcSection: some View {
        TVGlassSection(title: "DLC",
                       footer: dlcs.isEmpty ? "DLC .nsp 파일을 게임 폴더에 넣고 새로고침하면 여기에 나타납니다." : "켜 둔 DLC는 게임을 시작할 때 적용됩니다.") {
            if dlcs.isEmpty {
                emptyRow("DLC 파일이 없습니다")
            }
            ForEach(dlcs) { dlc in
                toggleRow(dlc.fileName, on: enabledDlc.contains(dlc.url.standardizedFileURL.path)) { on in
                    if !TVDlc.set(dlc, enabled: on, titleId: titleId) {
                        notice = TVNotice(title: "DLC를 켜지 못했습니다", message: "이 파일에서 이 게임의 DLC를 찾지 못했습니다. 키(title.keys)를 확인하세요.")
                    }
                    enabledDlc = TVDlc.enabled(titleId)
                }
            }
        }
    }

    private var modSection: some View {
        TVGlassSection(title: "모드",
                       footer: "모드 폴더: \(modsHint)/<모드 이름>/romfs·exefs") {
            if mods.isEmpty {
                emptyRow("모드가 없습니다")
            }
            ForEach(mods) { mod in
                toggleRow(mod.name, on: mod.enabled) { on in
                    TVMods.set(mod, enabled: on, titleId: titleId)
                    mods = TVMods.list(titleId)
                }
            }
        }
    }

    private var cheatSection: some View {
        TVGlassSection(title: "치트",
                       footer: "치트 파일: \(modsHint)/cheats/<빌드 ID>.txt — 게임을 시작할 때 적용되며, 실행하는 버전과 빌드 ID가 다른 치트는 무시됩니다.") {
            if cheats.isEmpty {
                emptyRow("치트가 없습니다")
            }
            ForEach(cheats) { cheat in
                toggleRow(cheat.name, on: cheat.enabled) { on in
                    TVCheats.set(cheat, enabled: on, in: cheats, titleId: titleId)
                    cheats = TVCheats.list(titleId)
                }
            }
        }
    }

    private var settingsSection: some View {
        TVGlassSection(title: "게임별 설정",
                       footer: ownSettings ? "이 게임은 자기 설정으로 시작합니다." : "설정 탭의 값으로 시작합니다.") {
            NavigationLink {
                TVGameSettingsView(game: game, title: title) { ownSettings = $0 }
            } label: {
                HStack {
                    Image(systemName: ownSettings ? "slider.horizontal.3" : "slider.horizontal.below.square.filled.and.square")
                    Text(ownSettings ? "이 게임만의 설정 사용 중" : "이 게임만의 설정 만들기")
                    Spacer()
                    Image(systemName: "chevron.right")
                }
            }
            .buttonStyle(TVGlassRowStyle())
        }
    }

    private var infoSection: some View {
        TVGlassSection(title: "정보") {
            infoLine("타이틀 ID", game.titleId.uppercased())
            infoLine("파일", game.fileURL.lastPathComponent)
            infoLine("amiibo", "게임이 amiibo를 읽을 때 화면 위에 안내가 뜨면 일시정지 메뉴 → amiibo")
        }
    }

    // MARK: Rows

    private func choiceRow(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 18) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                Text(text).lineLimit(1)
                Spacer()
            }
        }
        .buttonStyle(TVGlassRowStyle())
    }

    private func toggleRow(_ text: String, on: Bool, change: @escaping (Bool) -> Void) -> some View {
        Button {
            change(!on)
        } label: {
            HStack(spacing: 18) {
                Image(systemName: on ? "checkmark.square.fill" : "square")
                Text(text).lineLimit(1)
                Spacer()
                Text(on ? "켬" : "끔").font(.callout)
            }
        }
        .buttonStyle(TVGlassRowStyle())
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text).font(.title3).foregroundColor(.white.opacity(0.55)).padding(.horizontal, 28).padding(.vertical, 14)
    }

    private func infoLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 20) {
            Text(label).foregroundColor(.white.opacity(0.6)).frame(width: 170, alignment: .leading)
            Text(value)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var modsHint: String { "mods/contents/\(titleId)" }

    // MARK: Actions

    private func reload() {
        selectedUpdate = TVUpdates.selected(titleId)
        enabledDlc = TVDlc.enabled(titleId)
        mods = TVMods.list(titleId)
        cheats = TVCheats.list(titleId)
        ownSettings = TVGameSettings.shared.values(for: titleId) != nil
    }

    private func selectUpdate(_ update: TVAddon?) {
        TVUpdates.select(update, among: updates, titleId: titleId)
        selectedUpdate = TVUpdates.selected(titleId)
    }

    private func play() {
        if let block = emulator.launchBlock() {
            notice = TVNotice(title: block.title, message: block.message)
            return
        }
        launch(game)
    }
}

/// A game's own settings: everything that can differ per game, starting from the
/// global values when first turned on.
struct TVGameSettingsView: View {
    let game: GameInfo
    let title: String
    let changed: (Bool) -> Void

    @State private var values: TVSettingsValues
    @State private var enabled: Bool

    init(game: GameInfo, title: String, changed: @escaping (Bool) -> Void) {
        self.game = game
        self.title = title
        self.changed = changed
        let own = TVGameSettings.shared.values(for: game.titleId)
        _values = State(initialValue: own ?? TVSettings.shared.values)
        _enabled = State(initialValue: own != nil)
    }

    var body: some View {
        Form {
            Section {
                Toggle("이 게임만의 설정 사용", isOn: $enabled)
            } footer: {
                Text("끄면 설정 탭의 값으로 시작합니다. 켜면 아래 값이 이 게임에만 적용됩니다 (게임을 시작할 때부터).")
            }
            if enabled {
                TVSettingsSections(values: $values, perGame: true)
            }
        }
        .navigationTitle(title)
        .background(TVAmbientBackdrop(image: TVIconCache.icon(for: game)))
        .onChange(of: enabled) { _ in save() }
        .onChange(of: values) { _ in save() }
    }

    private func save() {
        TVGameSettings.shared.set(enabled ? values : nil, for: game.titleId)
        changed(enabled)
        DiagLog.info(.ui, "game settings \(enabled ? "on" : "off") for \(game.titleId)", persist: true)
    }
}

/// Which firmware .zip was last installed (name, size, date), so the install
/// button disappears afterwards and comes back only for a different file.
private enum FirmwareRecord {
    private static let key = "tvInstalledFirmwareZip"

    private static func fingerprint(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? -1
        let date = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(url.lastPathComponent)|\(size)|\(Int(date))"
    }

    static func isInstalled(_ url: URL) -> Bool {
        UserDefaults.standard.string(forKey: key) == fingerprint(url)
    }

    static func remember(_ url: URL) {
        UserDefaults.standard.set(fingerprint(url), forKey: key)
    }
}
