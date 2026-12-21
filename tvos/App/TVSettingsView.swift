//
//  TVSettingsView.swift
//  MeloNX tvOS
//
//  Settings tab, laid out like the iOS settings (Graphics / System / Input /
//  Advanced) but with tvOS controls: Pickers open a list, Toggles flip with the
//  remote's select button. tvOS has no Slider, so volumes and scale are steps.
//  Changes apply from the next game start.
//
//  TVSettingsSections is shared with a game's own settings (TVGameSettingsView),
//  which show only what can differ per game.
//

import SwiftUI
import GameController
import Melo_Controller

struct TVSettingsView: View {
    @ObservedObject private var settings = TVSettings.shared
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            Form {
                TVSettingsSections(values: $settings.values, perGame: false)

                Section {
                    Button("기본값으로 되돌리기", role: .destructive) { confirmReset = true }
                } footer: {
                    Text("로그: \(TVPaths.logs.path)")
                }
            }
            .navigationTitle("설정")
            .background(TVAmbientBackdrop(image: nil))
        }
        .alert("모든 설정을 기본값으로 되돌릴까요?", isPresented: $confirmReset) {
            Button("되돌리기", role: .destructive) { settings.reset() }
            Button("취소", role: .cancel) {}
        }
    }
}

struct TVSettingsSections: View {
    @Binding var values: TVSettingsValues
    let perGame: Bool

    @ObservedObject private var controllers = TVControllers.shared

    var body: some View {
        Section {
            Picker("해상도 배율", selection: $values.resScale) {
                ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { scale in
                    Text(scale == 1 ? "1x (기본)" : "\(scale.formatted())x").tag(scale)
                }
            }
            Toggle("TV 모드 (도킹)", isOn: $values.dockedMode)
            choice("화면 비율", AspectRatio.allCases, $values.aspectRatio) { $0.displayName }
            Toggle("수직 동기화 (60fps 제한)", isOn: $values.vSyncSwitch)
            choice("안티에일리어싱", AntiAliasing.allCases, $values.antiAliasing) { $0.displayName }
            choice("스케일링 필터", ScalingFilter.allCases, $values.scalingFilter) { $0.displayName }
            Picker("이방성 필터링", selection: $values.maxAnisotropy) {
                Text("자동").tag(Float(-1))
                ForEach([Float(2), 4, 8, 16], id: \.self) { Text("\(Int($0))x").tag($0) }
            }
        } header: {
            Text("그래픽")
        } footer: {
            Text("해상도 배율과 TV 모드는 메모리와 GPU를 더 씁니다. 4GB Apple TV에서는 1x·휴대 모드가 안정적입니다.")
        }

        Section {
            Toggle("텍스처 재압축", isOn: $values.textureRecompression)
            Toggle("셰이더 캐시", isOn: $values.shaderCache)
            Toggle("비동기 셰이더 컴파일", isOn: $values.asyncShaderCompilation)
            choice("그래픽 백엔드 스레딩", BackendThreading.allCases, $values.backendThreading) { $0.displayName }
            Toggle("매크로 HLE", isOn: $values.macroHLE)
            Toggle("호스트 메모리 예산 추적", isOn: $values.hostMemoryBudget)
        } header: {
            Text("그래픽 고급")
        } footer: {
            Text("텍스처 재압축과 메모리 예산 추적은 메모리 부족 종료를 줄여 줍니다. 비동기 셰이더 컴파일은 처음 보는 장면의 끊김을 줄이는 대신 잠깐 그래픽이 빠져 보일 수 있습니다.")
        }

        Section {
            choice("시스템 언어", SystemLanguage.allCases, $values.language) { $0.displayName }
            choice("지역", NativeRegionCode.allCases, $values.region) { $0.displayName }
            Picker("게임 음량", selection: $values.audioVolume) {
                ForEach([Float(0), 0.25, 0.5, 0.75, 1.0], id: \.self) { Text("\(Int($0 * 100))%").tag($0) }
            }
            Toggle("PPTC (번역 캐시)", isOn: $values.ptc)
            Toggle("인터넷 접속 허용", isOn: $values.internetAccess)
            if !perGame {
                NavigationLink("유저 관리") { TVUsersView() }
                NavigationLink("세이브 백업") { TVBackupView() }
                Toggle("게임 종료 시 자동 백업", isOn: $values.autoBackup)
            }
        } header: {
            Text("시스템")
        } footer: {
            if !perGame {
                Text("유저 관리: 세이브를 나누거나 한 화면에서 여러 명이 하는 게임(모여봐요 동물의 숲 등)에 쓸 유저를 추가합니다. 자동 백업은 게임을 끝낼 때마다 세이브를 복사해 최근 \(TVBackup.keep)개를 남깁니다.")
            }
        }

        Section {
            choice("컨트롤러 종류", ControllerType.allCases.filter { $0 != .handheld && $0 != .pokeball },
                   $values.player1Type) { $0.displayName }
            Toggle("Switch A를 오른쪽 버튼에 (전체)", isOn: $values.swapFaceButtons)
            if !perGame {
                // By name: two pads of the same model share one choice
                ForEach(Array(Set(controllers.gamepads.map(\.name))).sorted(), id: \.self) { name in
                    Picker("\(name) — A 위치", selection: layoutBinding(name)) {
                        ForEach(TVControllers.FaceLayout.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                }
                NavigationLink("버튼 테스트") { TVButtonTestView() }
            }
        } header: {
            Text("입력")
        } footer: {
            Text("패드는 버튼을 위치로 알려 줍니다: 아래 버튼이 A입니다. 닌텐도 배치처럼 오른쪽 버튼을 A(확인)로 쓰려면 켜세요. 패드마다 다르게 하려면 패드별 A 위치를 고르고, 버튼 테스트에서 패드에 적힌 A를 눌러 Switch A가 나오는지 확인하세요. 일시정지: Siri Remote의 Menu 또는 패드 − + L R 동시 입력.")
        }

        if !perGame {
            Section {
                Toggle("메뉴 음악", isOn: $values.menuMusic)
                Picker("메뉴 음악 음량", selection: $values.menuMusicVolume) {
                    ForEach([Float(0.25), 0.5, 0.75, 1.0], id: \.self) { Text("\(Int($0 * 100))%").tag($0) }
                }
            } header: {
                Text("메뉴")
            } footer: {
                Text("직접 고른 음악을 쓰려면 \(TVMenuMusic.shared.musicFolder.path) 에 mp3·m4a 파일을 넣으세요.")
            }
        }

        Section {
            choice("메모리 관리 방식", MemoryManagerMode.allCases, $values.memoryManager) { $0.displayName }
            Toggle("RAM 확장 (8GB 게임용)", isOn: $values.expandRAM)
            Toggle("없는 서비스 무시", isOn: $values.ignoreMissingServices)
            if !perGame {
                Toggle("RAM 스왑 (저장 공간을 메모리로 사용, 앱 재시작 후 적용)", isOn: $values.guestSwap)
                Toggle("디버그 로그", isOn: $values.debugLogs)
                Toggle("Metal 성능 표시 (앱 재시작 후 적용)", isOn: $values.metalHUD)
            }
        } header: {
            Text("고급")
        }
    }

    private func layoutBinding(_ name: String) -> Binding<Int> {
        Binding(get: { values.faceLayouts[name] ?? 0 },
                set: { values.faceLayouts[name] = $0 == 0 ? nil : $0 })
    }

    /// Picker over a MeloNX option enum, stored by its Int id.
    private func choice<T: Identifiable>(_ title: String, _ cases: [T], _ selection: Binding<Int>,
                                         _ name: @escaping (T) -> String) -> some View where T.ID == Int {
        Picker(title, selection: selection) {
            ForEach(cases) { item in
                Text(name(item)).tag(item.id)
            }
        }
    }
}

// MARK: - Button test

/// Shows which Switch button each pad button reaches with the current layout, so
/// a pad printed with Nintendo labels can be checked: its printed A must give
/// Switch A.
struct TVButtonTestView: View {
    @ObservedObject private var controllers = TVControllers.shared
    @ObservedObject private var settings = TVSettings.shared
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("패드의 버튼을 누르세요").font(.title2.bold())
            Text("패드에 적힌 A를 눌렀을 때 'Switch A'가 나오면 맞습니다. 다르면 설정 → 입력에서 그 패드의 A 위치를 바꾸세요. 뒤로 가려면 Siri Remote의 Menu를 누르세요.")
                .font(.title3).foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                if lines.isEmpty {
                    Text("입력을 기다리는 중…").foregroundColor(.secondary)
                }
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.title3.monospaced())
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassPanel()
            Spacer()
        }
        .padding(80)
        .background(TVAmbientBackdrop(image: nil))
        .onAppear(perform: install)
        .onDisappear(perform: remove)
    }

    private func install() {
        for pad in controllers.gamepads {
            guard let gamepad = pad.nativeController?.extendedGamepad else { continue }
            let name = pad.name
            gamepad.valueChangedHandler = { (gamepad: GCExtendedGamepad, element: GCControllerElement) in
                guard let button = element as? GCControllerButtonInput, button.isPressed else { return }
                let physical: (String, PhysicalInput)?
                switch button {
                case gamepad.buttonA: physical = ("아래 면 버튼", .a)
                case gamepad.buttonB: physical = ("오른쪽 면 버튼", .b)
                case gamepad.buttonX: physical = ("왼쪽 면 버튼", .x)
                case gamepad.buttonY: physical = ("위 면 버튼", .y)
                case gamepad.leftShoulder: physical = ("L", .leftShoulder)
                case gamepad.rightShoulder: physical = ("R", .rightShoulder)
                case gamepad.leftTrigger: physical = ("ZL/LT", .leftTrigger)
                case gamepad.rightTrigger: physical = ("ZR/RT", .rightTrigger)
                case gamepad.buttonMenu: physical = ("Menu/Start", .menu)
                default: physical = (gamepad.buttonOptions.map { $0 === button } ?? false) ? ("Options/Select", .options) : nil
                }
                guard let physical else { return }
                let (label, input) = physical
                let mapping = TVControllers.mapping(for: pad, settings: settings.values)
                let targets = mapping.emulatedButtons(for: input).map(Self.switchName).joined(separator: ", ")
                let line = "\(name): \(label) → Switch \(targets.isEmpty ? "없음" : targets)"
                DispatchQueue.main.async {
                    lines.insert(line, at: 0)
                    if lines.count > 8 { lines.removeLast() }
                }
            }
        }
    }

    private func remove() {
        for pad in controllers.gamepads {
            pad.nativeController?.extendedGamepad?.valueChangedHandler = nil
        }
    }

    private static func switchName(_ button: VirtualControllerButton) -> String {
        switch button.id {
        case VirtualControllerButton.A.id: return "A"
        case VirtualControllerButton.B.id: return "B"
        case VirtualControllerButton.X.id: return "X"
        case VirtualControllerButton.Y.id: return "Y"
        case VirtualControllerButton.leftShoulder.id: return "L"
        case VirtualControllerButton.rightShoulder.id: return "R"
        case VirtualControllerButton.leftTrigger.id: return "ZL"
        case VirtualControllerButton.rightTrigger.id: return "ZR"
        case VirtualControllerButton.start.id: return "+"
        case VirtualControllerButton.back.id: return "−"
        case VirtualControllerButton.guide.id: return "HOME"
        default: return button.id
        }
    }
}

// MARK: - Save backups

struct TVBackupView: View {
    @ObservedObject private var emulator = TVEmulator.shared
    @State private var entries: [TVBackup.Entry] = []
    @State private var pendingRestore: TVBackup.Entry?
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Button("지금 백업") {
                    message = TVBackup.backup(reason: "직접 백업") ? "백업했습니다." : "백업하지 못했습니다. 로그를 확인하세요."
                    entries = TVBackup.list()
                }
            } footer: {
                Text("세이브와 유저 정보를 \(TVBackup.folder.path) 에 복사합니다. 최근 \(TVBackup.keep)개를 남깁니다. 앱 데이터는 저장 공간이 부족할 때 tvOS가 지울 수 있는 영역에 있으니, 중요한 세이브는 이 폴더를 파일 브라우저(Argo)로 NAS에 복사해 두세요.")
            }
            Section {
                if entries.isEmpty { Text("백업이 없습니다").foregroundColor(.secondary) }
                ForEach(entries) { entry in
                    Button {
                        pendingRestore = entry
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                            Text(entry.reason).font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .disabled(emulator.isRunning)
                }
            } header: {
                Text("복원")
            } footer: {
                Text("복원하면 지금 세이브를 먼저 백업한 뒤 고른 백업으로 바꿉니다.")
            }
        }
        .navigationTitle("세이브 백업")
        .onAppear { entries = TVBackup.list() }
        .alert("이 백업으로 복원할까요?", isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } })) {
            Button("복원", role: .destructive) {
                if let entry = pendingRestore {
                    message = TVBackup.restore(entry) ? "복원했습니다." : "복원하지 못했습니다. 로그를 확인하세요."
                    entries = TVBackup.list()
                }
                pendingRestore = nil
            }
            Button("취소", role: .cancel) { pendingRestore = nil }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("확인", role: .cancel) { message = nil }
        }
    }
}
