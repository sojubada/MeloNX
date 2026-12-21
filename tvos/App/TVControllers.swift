//
//  TVControllers.swift
//  MeloNX tvOS
//
//  Tracks connected game controllers and attaches them to the emulator.
//
//  Input itself is the iOS code, unchanged: every pad is wrapped in
//  Core/Controllers/NativeController.swift, which reads its mapping from
//  ControllerMappingStore and forwards buttons, sticks, gyro and rumble to the
//  core. What the iOS ControllerManager adds on top (virtual on-screen pad, Steam
//  controllers, in-game menu navigation, settings UI) has no place on a TV.
//
//  Only pads with an extended gamepad profile count. The Siri Remote is a micro
//  gamepad with two buttons and a touch surface — it cannot play Switch games, so
//  it is never attached to a player slot. It still navigates the menus and its
//  Menu button pauses a running game (see TVEmulationViewController).
//

import Foundation
import GameController
import Melo_Controller
import Combine

final class TVControllers: ObservableObject {
    static let shared = TVControllers()

    /// Pads that can play, in connection order. Player 1 is the first one.
    @Published private(set) var gamepads: [NativeController] = []

    private var observers: [NSObjectProtocol] = []

    private init() {}

    func start() {
        GCController.shouldMonitorBackgroundEvents = false

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        })

        GCController.startWirelessControllerDiscovery(completionHandler: nil)
        refresh()
    }

    var hasGamepad: Bool { !gamepads.isEmpty }

    var summary: String {
        gamepads.isEmpty ? "연결 안 됨" : gamepads.map(\.name).joined(separator: ", ")
    }

    /// Re-reads GCController.controllers(), keeping existing wrappers so a pad that
    /// stays connected keeps its pointer (the core identifies a pad by it).
    func refresh() {
        let connected = GCController.controllers().filter { $0.extendedGamepad != nil }

        let gone = gamepads.filter { pad in !connected.contains(where: { $0 === pad.nativeController }) }
        for pad in gone {
            // cleanup() only drops the handlers; without this the core keeps the pad
            // as a connected player.
            Ryujinx.detachGamepad(pad.pointer)
            attachedIndexes[ObjectIdentifier(pad)] = nil
            pad.cleanup()
        }

        var kept = gamepads.filter { pad in connected.contains(where: { $0 === pad.nativeController }) }
        for controller in connected where !kept.contains(where: { $0.nativeController === controller }) {
            kept.append(NativeController(nativeController: controller))
        }

        for (index, pad) in kept.enumerated() {
            pad.nativeController?.playerIndex = GCControllerPlayerIndex(rawValue: min(index, 3)) ?? .indexUnset
        }

        gamepads = kept
        TVLog.write("controllers: \(GCController.controllers().map { "\($0.vendorName ?? "?")\($0.extendedGamepad != nil ? "[ext]" : "")" }.joined(separator: ", "))")

        if TVEmulator.shared.isRunning {
            attachNew()
        }
    }

    /// Attach only pads the core does not have yet, keeping the players already in
    /// the game on their slots. Re-attaching everything made the running game see
    /// every player disconnect and reconnect, which in Animal Crossing drops the
    /// second resident and pops the controller dialog whenever one pad blinks out.
    private func attachNew() {
        let settings = TVSettings.shared.active ?? TVSettings.shared.values
        let type: ControllerType = pick(settings.player1Type, .proController)
        var used = Set(attachedIndexes.values)

        for pad in gamepads {
            let key = ObjectIdentifier(pad)
            guard attachedIndexes[key] == nil else { continue }

            var index = 0
            while used.contains(index) { index += 1 }
            guard index < 8 else { break }

            used.insert(index)
            attachedIndexes[key] = index
            pad.controllerType = type
            pad.attach(index, controllerType: type)
            pad.applyMapping(Self.mapping(for: pad, settings: settings))
            TVLog.write("controller attached to player \(index + 1)")
        }
    }

    /// Detach everything, then attach pads to players 1…n with the controller type
    /// chosen in settings (Pro Controller by default)
    /// (the iOS default for every slot, see Options.controllerType1…8).
    func attachAll() {
        for pad in gamepads {
            Ryujinx.detachGamepad(pad.pointer)
        }
        let settings = TVSettings.shared.active ?? TVSettings.shared.values
        let type: ControllerType = pick(settings.player1Type, .proController)
        attachedIndexes.removeAll()

        for (index, pad) in gamepads.prefix(8).enumerated() {
            attachedIndexes[ObjectIdentifier(pad)] = index
            pad.controllerType = type
            pad.attach(index, controllerType: type)
            let layout = Self.faceLayout(for: pad.name, settings: settings)
            pad.applyMapping(Self.mapping(for: pad, settings: settings))
            TVLog.write("player \(index + 1): \(pad.name), Switch A on the \(layout == .right ? "right" : "bottom") button")
        }
    }

    enum FaceLayout: Int, CaseIterable, Identifiable {
        case automatic = 0, right = 1, bottom = 2
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .automatic: return "자동"
            case .right: return "오른쪽 (닌텐도 배치)"
            case .bottom: return "아래 (Xbox 배치)"
            }
        }
    }

    /// Pads that are likely printed with the Switch's labels (A on the right). Only a
    /// hint on the settings screen: whether GameController reports such a pad by
    /// position or by label is not known for every model, so the button test there
    /// decides, not this guess.
    static func hasNintendoLabels(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["8bitdo", "pro controller", "joy-con", "joycon", "nintendo", "snes", "nes controller", "n64", "sn30", "sf30"]
            .contains { lower.contains($0) }
    }

    /// Where the Switch's A ends up on this pad.
    static func faceLayout(for name: String, settings: TVSettingsValues) -> FaceLayout {
        switch FaceLayout(rawValue: settings.faceLayouts[name] ?? 0) ?? .automatic {
        case .right: return .right
        case .bottom: return .bottom
        case .automatic: return settings.swapFaceButtons ? .right : .bottom
        }
    }

    /// The saved mapping for this pad, with A↔B and X↔Y exchanged when the Switch's A
    /// should be the right-hand button (buttonA is the bottom one on every pad).
    static func mapping(for pad: NativeController, settings: TVSettingsValues) -> ControllerMapping {
        var mapping = ControllerMappingStore.shared.mapping(for: pad)
        guard faceLayout(for: pad.name, settings: settings) == .right else { return mapping }
        let a = mapping[.A], b = mapping[.B]
        let x = mapping[.X], y = mapping[.Y]
        mapping[.A] = b
        mapping[.B] = a
        mapping[.X] = y
        mapping[.Y] = x
        return mapping
    }

    func detachAll() {
        for pad in gamepads {
            Ryujinx.detachGamepad(pad.pointer)
        }
        attachedIndexes.removeAll()
    }

    /// Player slot per attached pad, so a pad that stays connected keeps its slot.
    private var attachedIndexes: [ObjectIdentifier: Int] = [:]
}
