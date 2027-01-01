import SwiftUI
import AVFoundation

enum MioKeys {
    static let grid = "library.grid"
    static let sort = "library.sort"
    static let ascending = "library.ascending"
    static let ambient = "player.ambient"
    static let brightnessGesture = "player.brightnessGesture"
    static let resume = "player.resume"
    static let holdRate = "player.holdRate"
    static let controlHideDelay = "player.controlHideDelay"
    static let mode = "player.mode"
    static let orientation = "player.orientation"
    static let haptics = "player.haptics"
    static let remaining = "player.remaining"
}

enum ControlHideDelay: Int, CaseIterable {
    case two = 2, three = 3, five = 5, ten = 10, never = 0
    static let defaultValue: ControlHideDelay = .five

    var title: String { self == .never ? "永不自动隐藏" : "\(rawValue) 秒" }
    var duration: Duration? { self == .never ? nil : .seconds(rawValue) }
}

func rateText(_ speed: Double) -> String {
    String(format: speed.truncatingRemainder(dividingBy: 0.5) == 0 ? "%.1f×" : "%.2f×", speed)
}

@main
struct MioApp: App {
    @UIApplicationDelegateAdaptor(MioOrientationDelegate.self) private var orientationDelegate
    @StateObject private var library = VideoLibrary()
    @State private var session: PlaybackSession?

    init() {
        setlocale(LC_NUMERIC, "C")
        UserDefaults.standard.register(defaults: [
            MioKeys.resume: true, MioKeys.ambient: true, MioKeys.holdRate: 2.0,
            MioKeys.mode: EndMode.stop.rawValue, MioKeys.orientation: "auto",
            MioKeys.grid: true, MioKeys.sort: "name", MioKeys.ascending: true,
            MioKeys.haptics: true, MioKeys.remaining: true,
            MioKeys.brightnessGesture: true,
            MioKeys.controlHideDelay: ControlHideDelay.defaultValue.rawValue
        ])
    }

    var body: some Scene {
        WindowGroup {
            LibraryTabs(playerPresented: session != nil) { movie, queue, source in
                guard session == nil else { return }
                session = PlaybackSession(movie, queue: queue, library: library, source: source)
            }
            .environmentObject(library)
            .modifier(PortraitLibraryLayout())
            .allowsHitTesting(session == nil)
            .accessibilityHidden(session != nil)
            // Keep the original navigation stack and its live thumbnail underneath
            // the player. A modal slide would race both scene rotations.
            .overlay {
                if let playback = session {
                    PlayerScreen(session: playback) {
                        if session === playback { session = nil }
                    }
                    .id(playback.id)
                    .ignoresSafeArea()
                    .transition(.identity)
                }
            }
            .statusBarHidden(session != nil)
            .persistentSystemOverlays(session == nil ? .automatic : .hidden)
        }
    }
}

/// Present in the library's coordinate space so UIKit never slides the scrim.
struct MovieInfoSheet: View {
    let url: URL
    let close: () -> Void
    @State private var details: MovieMetadata?

    var body: some View {
        MovieInfoPanel(metadata: details, close: close)
            .task(id: url) {
                let result = await MovieMetadata.load(url: url)
                if !Task.isCancelled { details = result }
            }
    }
}

struct SettingsView: View {
    @State private var feedback = PlaybackHaptics()
    @AppStorage(MioKeys.grid) private var grid = true
    @AppStorage(MioKeys.sort) private var sort = "name"
    @AppStorage(MioKeys.ascending) private var ascending = true
    @AppStorage(MioKeys.ambient) private var ambient = true
    @AppStorage(MioKeys.brightnessGesture) private var brightnessGesture = true
    @AppStorage(MioKeys.haptics) private var haptics = true
    @AppStorage(MioKeys.resume) private var resume = true
    @AppStorage(MioKeys.holdRate) private var holdRate = 2.0
    @AppStorage(MioKeys.mode) private var mode: EndMode = .stop
    @AppStorage(MioKeys.controlHideDelay) private var controlHideDelay: ControlHideDelay = .defaultValue
    @AppStorage(MioKeys.orientation) private var orientation = "auto"

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $resume) { Label("自动续播", systemImage: "play.circle") }
                Toggle(isOn: $ambient) { Label("氛围模式", systemImage: "light.max") }
                Toggle(isOn: $brightnessGesture) { Label("滑动调节亮度", systemImage: "sun.max") }
                Toggle(isOn: $haptics) { Label("播放触觉反馈", systemImage: "waveform") }
                Picker(selection: feedback.choice($mode)) {
                    ForEach(EndMode.allCases, id: \.self) { Text($0.title).tag($0) }
                } label: { Label("播放模式", systemImage: "repeat") }
                Picker(selection: $holdRate) {
                    ForEach([1.25, 1.5, 1.75, 2.0, 2.5, 3.0], id: \.self) { Text(rateText($0)).tag($0) }
                } label: { Label("长按倍速", systemImage: "speedometer") }
                Picker(selection: $orientation) {
                    Text("跟随影片比例").tag("auto")
                    Text("横屏").tag("wide")
                    Text("竖屏").tag("tall")
                } label: { Label("播放方向", systemImage: "rotate.right") }
                Picker(selection: feedback.choice($controlHideDelay)) {
                    ForEach(ControlHideDelay.allCases, id: \.self) { Text($0.title).tag($0) }
                } label: { Label("控件自动隐藏", systemImage: "timer") }
            } header: { Text("播放") } footer: {
                Text("左右滑动预览，双击两侧跳转 10 秒，双击中间播放或暂停。长按画面可临时切换倍速。")
                if brightnessGesture {
                    Text("在画面左半侧上滑调亮，下滑调暗。退出播放器时恢复原亮度。")
                }
            }
            Section("文件夹") {
                Picker("显示方式", selection: $grid) {
                    Text("网格").tag(true)
                    Text("列表").tag(false)
                }
                Picker("排序方式", selection: $sort) {
                    Text("名称").tag("name")
                    Text("大小").tag("size")
                    Text("修改时间").tag("date")
                }
                Picker("顺序", selection: $ascending) {
                    Text("升序").tag(true)
                    Text("降序").tag(false)
                }
            }
            Section {
                LabeledContent("Mio", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    .modifier(SubtitleCopyCleanup())
            } footer: {
                Text("视频在原文件夹中播放。截图直接保存到相册，播放记录仅保存在本机。")
            }
        }
        .navigationTitle("设置")
    }
}
