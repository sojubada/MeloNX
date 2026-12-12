//
//  TVUsers.swift
//  MeloNX tvOS
//
//  Switch user profiles. The core has always kept them (Library.cs add_user /
//  delete_user / select_user / get_users, stored in profiles.json next to the
//  saves), but nothing on screen reached them, so every game ran as the single
//  "MeloNX" profile.
//
//  Two things need profiles:
//    - Local multiplayer. In Animal Crossing one profile is one resident, so a
//      second player needs a second profile.
//    - "Which profile owns this save?". The game asks through the player select
//      applet (PlayerSelectApplet -> WindowBase.ShowPlayerSelectDialog), which
//      calls show_user_select here and waits for an id. With one profile the core
//      answers by itself and nothing pops up.
//
//  Each profile keeps its own save data, so the first profile must stay: it owns
//  every save made before this screen existed. The core refuses to delete it.
//

import SwiftUI
import Combine
import GameController
import UIKit

struct TVUser: Identifiable, Hashable {
    let id: String          // 32 hex characters
    let name: String
    let isCurrent: Bool     // the profile the core has open (player 1)
}

@MainActor
final class TVUsers: ObservableObject {
    static let shared = TVUsers()

    @Published private(set) var users: [TVUser] = []

    /// The first profile the core creates; it owns the pre-existing saves.
    static let defaultUserId = "00000000000000010000000000000000"

    static let nameLimit = 10   // Switch nickname length

    private init() {}

    func reload() {
        let array = get_users()
        defer { free_users(array) }

        var result: [TVUser] = []

        if let list = array.Users {
            for index in 0..<Int(array.Count) {
                let entry = list.advanced(by: index).pointee
                guard let idPtr = entry.UserId else { continue }
                let id = String(cString: idPtr)
                let name = entry.Name.map { String(cString: $0) } ?? ""
                result.append(TVUser(id: id, name: name.isEmpty ? "Player" : name, isCurrent: entry.IsOpened != 0))
            }
        }

        users = result
        DiagLog.info(.storage, "user profiles: \(result.count)")
    }

    func add(name: String) {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.nameLimit))
        guard !trimmed.isEmpty else { return }

        trimmed.withCString { add_user($0) }
        TVLog.write("user profile added")
        reload()
    }

    func delete(_ user: TVUser) {
        guard user.id != Self.defaultUserId else { return }

        user.id.withCString { delete_user($0) }
        TVLog.write("user profile deleted")
        reload()
    }

    func select(_ user: TVUser) {
        user.id.withCString { select_user($0) }
        TVLog.write("user profile selected")
        reload()
    }

}

/// The player select applet (WindowBase.ShowPlayerSelectDialog) asks which profile
/// a player is using and waits on its thread for the answer, so a cancel must send
/// one too. Kept out of TVUsers, which is main-actor state for the settings screen.
enum TVPlayerSelect {
    private struct UserSelectRequest: Decodable {
        struct Entry: Decodable {
            let userId: String
            let name: String
            let isOpened: Bool

            enum CodingKeys: String, CodingKey {
                case userId = "UserId", name = "Name", isOpened = "IsOpened"
            }
        }

        let title: String?
        let callbackId: String
        let users: [Entry]

        enum CodingKeys: String, CodingKey {
            case title = "Title", callbackId = "CallbackId", users = "Users"
        }
    }

    /// Called once at launch, after the core is initialised.
    static func register() {
        "show_user_select".withCString { name in
            RegisterCallback(name, { raw, _ in
                guard let raw else { return }
                let data = raw.load(as: CallbackData.self)
                guard let ptr = data.ptr, data.len > 0 else { return }
                let bytes = Data(bytes: ptr, count: Int(data.len))    // copy: the buffer is the caller's
                guard let request = try? JSONDecoder().decode(UserSelectRequest.self, from: bytes) else { return }
                DispatchQueue.main.async { TVPlayerSelect.present(request) }
            }, nil)
        }
        TVLog.write("player select callback registered")
    }

    private static func present(_ request: UserSelectRequest) {
        let resultName = "show_user_select_result_\(request.callbackId)"
        DiagLog.info(.ui, "player select: \(request.users.count) profiles")

        guard let host = topViewController() else {
            TVLog.write("player select: nothing to present on, cancelling")
            reply(resultName, userId: nil)
            return
        }

        let alert = UIAlertController(title: request.title?.isEmpty == false ? request.title : "플레이어 선택",
                                      message: "이 플레이어로 사용할 유저를 고르세요.",
                                      preferredStyle: .alert)

        // The game screen hands the remote and pads to UIKit while the list is up.
        let gameScreen = host as? GCEventViewController
        let previousInteraction = gameScreen?.controllerUserInteractionEnabled
        gameScreen?.controllerUserInteractionEnabled = true

        func finish(_ userId: String?) {
            if let previousInteraction { gameScreen?.controllerUserInteractionEnabled = previousInteraction }
            reply(resultName, userId: userId)
        }

        for entry in request.users {
            // The profile player 1 is using is marked, not blocked: a game that asks
            // which profile owns its save expects that one to be choosable.
            let title = entry.isOpened ? "\(entry.name) (1P)" : entry.name
            alert.addAction(UIAlertAction(title: title, style: .default) { _ in
                finish(entry.userId)
            })
        }

        // Without this the game would wait for an answer that never comes.
        alert.addAction(UIAlertAction(title: "취소", style: .cancel) { _ in
            finish(nil)
        })

        host.present(alert, animated: true)
    }

    /// The chosen id back to the waiting core thread; nil = cancelled.
    private static func reply(_ name: String, userId: String?) {
        name.withCString { cName in
            if let bytes = userId?.data(using: .utf8), !bytes.isEmpty {
                bytes.withUnsafeBytes { buffer in
                    _ = InvokeCallback(cName, buffer.baseAddress, Int32(bytes.count))
                }
            } else {
                _ = InvokeCallback(cName, nil, 0)
            }
        }
    }

    private static func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.windows.first(where: \.isKeyWindow) }
            .first ?? UIApplication.shared.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

// MARK: - Settings screen

struct TVUsersView: View {
    @ObservedObject private var store = TVUsers.shared
    @State private var newName = ""
    @State private var pendingDelete: TVUser?

    var body: some View {
        Form {
            Section {
                ForEach(store.users) { user in
                    HStack {
                        Text(user.name)
                        if user.isCurrent {
                            Text("사용 중").foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !user.isCurrent {
                            Button("선택") { store.select(user) }
                        }
                        if user.id != TVUsers.defaultUserId {
                            Button("삭제", role: .destructive) { pendingDelete = user }
                        }
                    }
                }
            } header: {
                Text("유저")
            } footer: {
                Text("유저마다 세이브가 따로 저장됩니다. 선택한 유저로 게임이 시작됩니다. 모여봐요 동물의 숲처럼 한 화면에서 여러 명이 하는 게임은 유저를 사람 수만큼 만든 뒤, 게임이 유저를 물어볼 때 고르면 됩니다. 첫 번째 유저는 기존 세이브를 가지고 있어 지울 수 없습니다.")
            }

            Section {
                TextField("이름 (최대 \(TVUsers.nameLimit)자)", text: $newName)
                Button("유저 추가") {
                    store.add(name: newName)
                    newName = ""
                }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("새 유저")
            }
        }
        .navigationTitle("유저 관리")
        .onAppear { store.reload() }
        .alert("\(pendingDelete?.name ?? "") 유저를 지울까요?",
               isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button("삭제", role: .destructive) {
                if let user = pendingDelete { store.delete(user) }
                pendingDelete = nil
            }
            Button("취소", role: .cancel) { pendingDelete = nil }
        }
        .onDisappear { pendingDelete = nil }
    }
}
