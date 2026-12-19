//
//  TVLibraryView.swift
//  MeloNX tvOS
//
//  Home screen: status of everything a launch needs, then the games.
//  Sized for a 55" TV seen from about 3 m: tvOS focus engine, large type.
//

import SwiftUI
import UIKit

/// Top tabs, as in the iOS app (Games / Settings).
struct TVHomeView: View {
    let launch: (GameInfo) -> Void

    var body: some View {
        TabView {
            TVLibraryView(launch: launch)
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

    @State private var notice: Notice?
    @State private var installingFirmware = false

    private let columns = [GridItem(.adaptive(minimum: 300, maximum: 360), spacing: 48)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                header
                status
                actions
                if emulator.games.isEmpty {
                    emptyState
                } else {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 56) {
                        ForEach(emulator.games) { game in
                            Button { start(game) } label: { GameTile(game: game) }
                                .buttonStyle(.card)
                        }
                    }
                }
                if !emulator.unsupportedGames.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("열 수 없는 게임 파일").font(.headline)
                        ForEach(emulator.unsupportedGames, id: \.self) { Text($0) }
                    }
                    .font(.callout)
                    .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 90)
            .padding(.vertical, 60)
        }
        .onAppear { emulator.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            emulator.refresh()      // JIT may have been turned on by TrollStore meanwhile
        }
        .alert(item: $notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("확인")))
        }
    }

    // MARK: Sections

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("MeloNX").font(.system(size: 76, weight: .bold))
            Text("for tvOS").font(.title2).foregroundColor(.secondary)
            Spacer()
            Text(appVersion).font(.headline).foregroundColor(.secondary)
        }
    }

    private var status: some View {
        HStack(spacing: 28) {
            StatusChip(label: "JIT", value: emulator.jitAvailable ? "사용 가능" : "없음", ok: emulator.jitAvailable)
            StatusChip(label: "게임패드", value: controllers.summary, ok: controllers.hasGamepad)
            StatusChip(label: "prod.keys", value: TVPaths.hasProdKeys ? "있음" : "없음", ok: TVPaths.hasProdKeys)
            StatusChip(label: "펌웨어", value: emulator.firmwareVersion.isEmpty ? "미설치" : emulator.firmwareVersion,
                       ok: !emulator.firmwareVersion.isEmpty, optional: true)
            StatusChip(label: "메모리", value: memoryText, ok: TVMemory.raisedLimit, optional: true)
        }
    }

    private var actions: some View {
        HStack(spacing: 32) {
            Button {
                emulator.refresh()
            } label: {
                Label("새로고침", systemImage: "arrow.clockwise")
            }
            if !emulator.jitAvailable {
                Button {
                    TVJIT.request(automatic: false) { ok in
                        if !ok {
                            notice = Notice(title: "JIT를 켜지 못했습니다",
                                            message: "이 TrollStore는 앱 안에서의 JIT 요청을 받지 않습니다.\nMeloNX를 종료한 뒤 TrollStore 앱 목록에서 MeloNX → \"Open with JIT\"로 실행하세요.")
                        }
                    }
                } label: {
                    Label("JIT 켜기 (TrollStore)", systemImage: "bolt.fill")
                }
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
                }
                .disabled(installingFirmware)
            }
            Spacer()
            Text(TVPaths.root.path)
                .font(.callout.monospaced())
                .foregroundColor(.secondary)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(emulator.loading ? "게임을 찾는 중…" : "게임이 없습니다")
                .font(.title2.bold())
            Group {
                Text("파일 브라우저로 아래 폴더에 복사한 뒤 새로고침을 누르세요.")
                Text("게임 .nsp .xci .nro → \(TVPaths.roms.path)")
                Text("prod.keys, title.keys → \(TVPaths.keys.path)")
                Text("펌웨어 .zip → \(TVPaths.firmware.path)")
                Text("로그: \(TVPaths.logs.path)")
            }
            .font(.title3)
            .foregroundColor(.secondary)
        }
        .padding(.top, 20)
    }

    // MARK: Actions

    private func start(_ game: GameInfo) {
        if let block = emulator.launchBlock() {
            notice = Notice(title: block.title, message: block.message)
            return
        }
        launch(game)
    }

    private func install(_ url: URL) {
        installingFirmware = true
        emulator.installFirmware(from: url) { error in
            installingFirmware = false
            if let error {
                notice = Notice(title: "펌웨어 설치 실패", message: error)
            } else {
                FirmwareRecord.remember(url)
                notice = Notice(title: "펌웨어 설치 완료", message: emulator.firmwareVersion)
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

private struct Notice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

private struct StatusChip: View {
    let label: String
    let value: String
    let ok: Bool
    var optional = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption).foregroundColor(.secondary)
            HStack(spacing: 10) {
                Image(systemName: ok ? "checkmark.circle.fill" : (optional ? "minus.circle.fill" : "xmark.octagon.fill"))
                    .foregroundColor(ok ? .green : (optional ? .yellow : .red))
                Text(value).font(.headline).lineLimit(1)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.08)))
    }
}

private struct GameTile: View {
    let game: GameInfo

    var body: some View {
        VStack(spacing: 14) {
            Group {
                if let icon = game.icon, game.iconData != nil {
                    Image(uiImage: icon).resizable().aspectRatio(1, contentMode: .fill)
                } else {
                    ZStack {
                        Color.white.opacity(0.08)
                        Image(systemName: "gamecontroller.fill").font(.system(size: 80)).foregroundColor(.secondary)
                    }
                }
            }
            .frame(width: 300, height: 300)
            .clipped()

            VStack(spacing: 4) {
                Text(game.titleName.isEmpty ? game.fileURL.deletingPathExtension().lastPathComponent : game.titleName)
                    .font(.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(game.version.isEmpty ? game.titleId : "v\(game.version)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(width: 300)
            .padding(.bottom, 16)
        }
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
