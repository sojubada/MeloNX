//
//  TVAmiibo.swift
//  MeloNX tvOS
//
//  Virtual amiibo. When a game opens its amiibo reader (Horizon.SearchingForAmiibo),
//  the game screen says so, and the pause menu offers the amiibo this game uses.
//  The pick goes to the core's virtual amiibo (Library.cs scan_amiibo), which keeps
//  its data in system/amiibo/<id>.json like Ryujinx does.
//
//  The list is Ryujinx's (Ryubing/Nfc tags.json, AmiiboAPI data with the Switch
//  games each figure works with). The build bundles a copy; a newer one downloaded
//  at run time is kept in system/amiibo/Amiibo.json.
//

import SwiftUI
import UIKit

struct TVAmiiboEntry: Decodable, Identifiable, Hashable {
    let name: String
    let head: String
    let tail: String
    let amiiboSeries: String?
    let gameSeries: String?
    let gamesSwitch: [Game]?

    var id: String { head + tail }

    struct Game: Decodable, Hashable {
        let gameID: [String]?
        let gameName: String?
    }

    func works(with titleId: String) -> Bool {
        gamesSwitch?.contains { $0.gameID?.contains { $0.caseInsensitiveCompare(titleId) == .orderedSame } ?? false } ?? false
    }
}

private struct TVAmiiboFile: Decodable {
    let amiibo: [TVAmiiboEntry]
}

enum TVAmiibo {
    static let remote = URL(string: "https://raw.githubusercontent.com/Ryubing/Nfc/refs/heads/main/tags.json")!
    static var cached: URL { TVPaths.root.appendingPathComponent("system/amiibo/Amiibo.json") }

    private static var loaded: [TVAmiiboEntry]?
    private static var refreshed = false

    /// Cached download first, then the bundled copy.
    static func list() -> [TVAmiiboEntry] {
        if let loaded { return loaded }
        let sources = [cached, Bundle.main.url(forResource: "amiibo", withExtension: "json")].compactMap { $0 }
        for source in sources {
            if let data = try? Data(contentsOf: source),
               let file = try? JSONDecoder().decode(TVAmiiboFile.self, from: data), !file.amiibo.isEmpty {
                loaded = file.amiibo
                DiagLog.info(.emulation, "amiibo list: \(file.amiibo.count) from \(source.lastPathComponent)")
                return file.amiibo
            }
        }
        return []
    }

    /// Fetches the current list once per app run (new figures), in the background.
    static func refresh(completion: @escaping () -> Void) {
        guard !refreshed else { return }
        refreshed = true
        URLSession.shared.dataTask(with: remote) { data, _, error in
            guard let data, (try? JSONDecoder().decode(TVAmiiboFile.self, from: data)) != nil else {
                if let error { DiagLog.warn(.emulation, "amiibo list download failed", detail: error.localizedDescription) }
                return
            }
            try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cached, options: .atomic)
            DispatchQueue.main.async {
                loaded = nil
                completion()
            }
        }.resume()
    }

    /// The reader the running game is waiting on, or nil.
    static var waitingDevice: Int? {
        let device = Int(amiibo_searching_device())
        return device >= 0 ? device : nil
    }

    static func scan(_ entry: TVAmiiboEntry) -> Bool {
        let placed = entry.id.withCString { scan_amiibo($0, 0) } != 0
        TVLog.write("amiibo \(placed ? "placed" : "not placed"): \(entry.name) (\(entry.id))")
        return placed
    }
}

/// The amiibo list shown over the paused game.
struct TVAmiiboPicker: View {
    let titleId: String
    let done: (Bool) -> Void

    @State private var showAll = false
    @State private var entries: [TVAmiiboEntry] = TVAmiibo.list()

    private var shown: [TVAmiiboEntry] {
        let forGame = entries.filter { $0.works(with: titleId) }
        return (showAll || forGame.isEmpty ? entries : forGame)
            .sorted { ($0.amiiboSeries ?? "", $0.name) < ($1.amiiboSeries ?? "", $1.name) }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("amiibo").font(.largeTitle.bold())
                        Text(entries.isEmpty ? "amiibo 목록을 받는 중입니다…" :
                             "게임이 amiibo를 기다리고 있습니다. 올릴 amiibo를 고르세요.")
                            .font(.title3).foregroundColor(.white.opacity(0.7))
                    }
                    Spacer()
                    Button(showAll ? "이 게임용만" : "전체 보기") { showAll.toggle() }
                        .buttonStyle(TVGlassRowStyle())
                        .frame(width: 280)
                    Button("취소") { done(false) }
                        .buttonStyle(TVGlassRowStyle())
                        .frame(width: 200)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(shown) { entry in
                            Button {
                                done(TVAmiibo.scan(entry))
                            } label: {
                                HStack {
                                    Text(entry.name)
                                    Spacer()
                                    Text(entry.amiiboSeries ?? "").foregroundColor(.secondary).font(.callout)
                                }
                            }
                            .buttonStyle(TVGlassRowStyle())
                        }
                    }
                    .padding(8)
                }
            }
            .glassPanel(36, padding: 48)
            .padding(80)
        }
        .onAppear {
            TVAmiibo.refresh { entries = TVAmiibo.list() }
        }
        // Menu on the remote would dismiss the screen behind our back and leave the
        // game paused with no menu
        .onExitCommand { done(false) }
    }
}
