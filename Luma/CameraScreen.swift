import SwiftUI
import AVFoundation
import AVKit
import Photos
import ImageIO
import TipKit
import PhotosUI

@main
struct LumaApp: App {
    init() {
        try? Tips.configure([.displayFrequency(.immediate)])
        #if targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "introSeen") { Tips.hideAllTipsForTesting() }
        #endif
    }
    var body: some Scene { WindowGroup { CameraScreen().preferredColorScheme(.dark) } }
}

// System tips (TipKit) instead of a custom intro: they follow the iOS look and show once.
struct ModeTip: Tip {
    var title: Text { Text("左右滑动切换人像") }
    var message: Text? { Text("在取景器上左右滑动，或轻点下方的模式名。") }
    var image: Image? { Image(systemName: "hand.draw") }
}
struct CompareTip: Tip {
    var title: Text { Text("按住对比原片") }
    var message: Text? { Text("按住照片，查看 AI 调色与裁切之前的样子。") }
    var image: Image? { Image(systemName: "square.split.2x1") }
}

let apertures: [Float] = [1.4, 2, 2.8, 4, 5.6, 8, 11, 16]

private func number(_ v: Double) -> String {
    if v < 1 { return String(format: ".%.0f", v * 10) }
    return v.rounded() == v ? String(format: "%.0f", v) : String(format: "%.1f", v)
}

private struct TuneStrip: View {
    @Binding var value: ColourTune
    var finish: () -> Void
    @State private var channel = 0
    private var axis: Binding<Double> {
        switch channel {
        case 1: return $value.warmth
        case 2: return $value.tint
        default: return $value.mix
        }
    }
    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Picker("色彩", selection: $channel) {
                    Text("AI 强度").tag(0)
                    Text("冷暖").tag(1)
                    Text("色调").tag(2)
                }.pickerStyle(.segmented)
                Button { value = ColourTune(); finish() } label: {
                    Image(systemName: "arrow.counterclockwise")
                }.accessibilityLabel("还原默认调色")
            }
            HStack {
                Text(["原色","冷","绿"][channel])
                Slider(value: axis, in: channel == 0 ? 0.0...1.0 : -1.0...1.0, step: 0.05) { dragging in
                    if !dragging { finish() }
                }.id(channel)
                Text(["自动","暖","洋红"][channel])
                Text(String(format: channel == 0 ? "%.0f%%" : "%+.0f", axis.wrappedValue*100))
                    .monospacedDigit().frame(width: 42)
            }.font(.caption)
        }
    }
}

struct CameraScreen: View {
    @StateObject private var camera = Capture()
    @Environment(\.scenePhase) private var phase
    @State private var settings = false
    @State private var review = false
    @State private var grid = false
    @State private var guides = true
    @State private var pose = 0
    @State private var showTune = false
    @State private var adjustImport = false
    @State private var draft = ColourTune()
    @State private var timer = 0
    @State private var count = 0
    @State private var timerTask: Task<Void, Never>?
    @State private var lastTap: CGPoint?
    @State private var flash = false
    @State private var replace = false
    @State private var zoomBase: CGFloat?
    @State private var shots = 0
    @State private var comparing = false
    @State private var apertureOpen = false
    @State private var picked: PhotosPickerItem?
    @State private var player: AVPlayer?
    @State private var openImport = false
    @State private var loadingPhoto = false
    private var editing: Bool { loadingPhoto || camera.importBusy }
    private let modeTip = ModeTip()
    private let compareTip = CompareTip()
    private var plan: Plan { camera.meter.plan }
    private var portrait: Bool { camera.options.mode == .portrait }
    private var enabled: Bool { camera.ready && !camera.busy && !editing && !settings && !review && !replace && phase == .active }
    private var settled: Bool {
        if let f = plan.framing, !f.zoomable {
            guard let line = f.line, let aim = f.aim else { return false }
            return abs(line - aim) < 0.055 && !plan.moving
        }
        return camera.options.ai && camera.meter.director == .ai && plan.framing != nil && !plan.moving }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            VStack(spacing: 0) {
                header.frame(height: 52)
                finder.frame(width: w, height: w * 4 / 3)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                Spacer(minLength: 0)
                Group { if portrait { apertureControl } else { zoomControl } }.frame(height: 50)
                modes.frame(height: 38)
                controls.frame(height: 96).padding(.bottom, 4)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden()
        .onCameraCaptureEvent(isEnabled: enabled) { event in
            if event.phase == .ended { shutter() }
        }
        .onAppear {
            if phase == .active { camera.activate(true) }
            #if targetEnvironment(simulator)
            let d = UserDefaults.standard
            if d.string(forKey: "LumaMode") == "portrait" { camera.options.mode = .portrait }
            if d.string(forKey: "LumaSheet") == "settings" { settings = true }
            if d.bool(forKey: "LumaGrid") { grid = true }
            if d.bool(forKey: "LumaAperture") { apertureOpen = true }
            if d.bool(forKey: "LumaLive") { camera.options.live = true }
            if d.bool(forKey: "LumaImport") {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    camera.demoImport()
                    review = true
                }
            }
            if d.bool(forKey: "LumaShoot") {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    camera.shoot(); shots += 1
                    try? await Task.sleep(for: .seconds(5))
                    comparing = d.bool(forKey: "LumaCompare")
                    review = true
                }
            }
            #endif
        }
        .onChange(of: phase) { _, newValue in
            if newValue != .active { cancelTimer() }
            camera.activate(newValue == .active)
        }
        .onChange(of: plan.scene) { _, _ in pose = 0 }
        .onChange(of: picked) { _, item in
            guard let item, !editing else { return }
            player?.pause()
            player = nil
            comparing = false
            loadingPhoto = true
            if settings { openImport = true; settings = false } else { review = true }
            Task { @MainActor in
                defer { loadingPhoto = false; picked = nil }
                if let data = try? await item.loadTransferable(type: Data.self) {
                    draft = ColourTune()
                    adjustImport = false
                    camera.importPhoto(data)
                } else {
                    openImport = false
                    review = false
                    camera.notice = "无法读取这张照片"
                }
            }
        }
        .onChange(of: camera.options.mode) { _, _ in apertureOpen = false; modeTip.invalidate(reason: .actionPerformed) }
        .sensoryFeedback(.selection, trigger: camera.options.mode)
        .sensoryFeedback(.impact(weight: .light), trigger: settled)
        .sensoryFeedback(.impact(weight: .medium), trigger: shots)
        .task(id: camera.notice) {
            if camera.notice != nil {
                try? await Task.sleep(for: .seconds(2.4))
                if !Task.isCancelled { camera.notice = nil }
            }
        }
        .sheet(isPresented: $settings, onDismiss: {
            if openImport { openImport = false; review = true }
        }) { preferences.presentationDetents([.medium, .large]) }
        .sheet(isPresented: $review, onDismiss: {
            player?.pause()
            player = nil
            comparing = false
        }) { reviewScreen.interactiveDismissDisabled(editing) }
        .confirmationDialog("上张照片未保存，继续拍摄会替换它", isPresented: $replace, titleVisibility: .visible) {
            Button("查看上张照片") { review = true }
            Button("继续拍摄", role: .destructive) { startTimer() }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: Top bar (system glass buttons, as in the Camera app)

    private var aiTitle: String {
        switch camera.meter.director {
        case .off: return "AI 关"
        case .user: return "手动"
        case .ai: return plan.framing.map { "AI · " + $0.label } ?? "AI"
        }
    }

    private var header: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button { camera.options.flash.toggle() } label: {
                    Image(systemName: camera.options.flash ? "bolt.badge.automatic.fill" : "bolt.slash.fill")
                        .foregroundStyle(camera.options.flash ? .yellow : .primary)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .disabled(!camera.meter.flash)
                .accessibilityLabel(camera.options.flash ? "闪光灯自动" : "闪光灯关闭")
                Button { camera.options.live.toggle() } label: {
                    Image(systemName: camera.meter.liveActive ? "livephoto" : "livephoto.slash")
                        .foregroundStyle(camera.meter.liveActive ? .yellow : .primary)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .disabled(camera.busy || !camera.meter.liveSupported)
                .accessibilityLabel(camera.meter.liveSupported ? (camera.meter.liveActive ? "实况照片开" : "实况照片关") : "当前镜头不支持实况")
                Spacer(minLength: 0)
                Button {
                    switch camera.meter.director {
                    case .user: camera.resumeAI()
                    case .off: camera.options.ai = true
                    case .ai: settings = true
                    }
                } label: {
                    Label(aiTitle, systemImage: camera.meter.director == .user ? "hand.raised" : "sparkles")
                        .font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                        .foregroundStyle(camera.meter.director == .ai ? .yellow : .primary)
                }
                .buttonStyle(.glass)
                .accessibilityHint(camera.meter.director == .user ? "交还 AI 构图" : "")
                Spacer(minLength: 0)
                Button { timer = timer == 0 ? 3 : (timer == 3 ? 10 : 0) } label: {
                    if timer > 0 { Text("\(timer)s").font(.footnote.bold()).foregroundStyle(.yellow) }
                    else { Image(systemName: "timer") }
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel("定时 \(timer) 秒")
                Button { settings = true } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.glass).buttonBorderShape(.circle)
                    .accessibilityLabel("设置")
            }
        }
        .padding(.horizontal, 14)
        .disabled(count > 0)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    // MARK: Viewfinder

    private var finder: some View {
        GeometryReader { g in
            ZStack(alignment: .bottom) {
                Color(white: 0.06)
                Feed(finder: camera.finder)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        camera.tap(CGPoint(x: location.x / g.size.width, y: location.y / g.size.height))
                        lastTap = location
                    }
                    .simultaneousGesture(MagnifyGesture().onChanged { v in
                        if zoomBase == nil { zoomBase = camera.meter.zoom }
                        camera.zoom(min(15, max(0.5, (zoomBase ?? 1) * v.magnification)))
                    }.onEnded { _ in zoomBase = nil })
                    .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { v in
                        guard !camera.busy, abs(v.translation.width) > 80, abs(v.translation.height) < 70, count == 0 else { return }
                        camera.options.mode = v.translation.width < 0 ? .portrait : .photo
                    })
                if camera.ready {
                    Overlay(plan: plan, grid: grid, guides: guides, ai: camera.options.ai && !camera.meter.liveActive,
                            roll: camera.meter.roll, level: camera.options.level)
                        .allowsHitTesting(false)
                        .animation(.smooth(duration: 0.4), value: plan.aiCrop)
                    if let tap = lastTap {
                        RoundedRectangle(cornerRadius: 4).stroke(.yellow, lineWidth: 1)
                            .frame(width: 64, height: 64).position(tap).allowsHitTesting(false)
                            .task(id: tap) {
                                try? await Task.sleep(for: .seconds(1))
                                if !Task.isCancelled { lastTap = nil }
                            }
                    }
                    if !camera.fullscreen && count == 0 {
                        if camera.options.look == .auto {
                            VStack(alignment: .trailing, spacing: 8) {
                                Button { withAnimation(.smooth) { showTune.toggle() } } label: {
                                    Image(systemName: showTune ? "xmark" : "slider.horizontal.3")
                                        .foregroundStyle(showTune ? .yellow : .white)
                                }.buttonStyle(.glass).buttonBorderShape(.circle).accessibilityLabel("微调色彩")
                                if showTune {
                                    TuneStrip(value: $camera.options.tuning, finish: {})
                                        .padding(12).glassEffect(.regular, in: .rect(cornerRadius: 18))
                                }
                            }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        }
                        if guides { hintChip.padding(.bottom, 12) }
                    }
                    if count > 0 {
                        Text("\(count)").font(.system(size: 110, weight: .thin, design: .rounded))
                            .contentTransition(.numericText(countsDown: true))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if let problem = camera.problem {
                    ContentUnavailableView {
                        Label("相机不可用", systemImage: "camera")
                    } description: {
                        Text(problem)
                    } actions: {
                        Button("重试") { camera.activate(true) }.buttonStyle(.glass)
                        systemSettings
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    ProgressView().frame(maxHeight: .infinity)
                }
                if let notice = camera.notice {
                    Text(notice).font(.subheadline.weight(.medium))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                        .frame(maxHeight: .infinity)
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
                if flash { Color.black.opacity(0.7).allowsHitTesting(false) }
            }
            .animation(.smooth, value: camera.notice)
        }
    }

    // What the person can still do that the AI cannot: move, step back, pose.
    private var hint: String {
        if let f = plan.framing, camera.options.ai {
            if !f.zoomable { return plan.scene + " · " + plan.direction }
            let outside = f.view.minX < -0.08 || f.view.maxX > 1.08 || f.view.minY < -0.08 || f.view.maxY > 1.08
            if outside && camera.meter.zoom <= camera.meter.minZoom * 1.03 { return "后退一步，画面装不下" }
            if plan.moving { return "动态抓拍，AI 暂不裁切" }
            if camera.meter.director == .ai { return plan.scene + " · 取景已就位" }
        }
        if portrait && plan.subject == nil { return "让人物或主体进入画面" }
        return plan.direction
    }

    private var displayedHint: String {
        if plan.framing?.zoomable == false && pose > 0 {
            let index = pose % (plan.poses.count + 1)
            return index == 0 ? hint : plan.poses[index-1]
        }
        return plan.people > 0 && guides ? hint + "  " + plan.poses[pose % plan.poses.count] : hint
    }
    private var hintChip: some View {
        Button { pose += 1 } label: {
            HStack(spacing: 6) {
                Image(systemName: settled ? "checkmark.circle.fill" : (plan.people > 0 ? "figure.stand" : "viewfinder"))
                    .foregroundStyle(settled ? .yellow : .primary)
                    .contentTransition(.symbolEffect(.replace))
                Text(displayedHint)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .animation(.smooth, value: hint)
        .accessibilityHint("切换拍摄建议")
    }

    // MARK: Zoom and aperture

    private func isCurrent(_ factor: CGFloat) -> Bool {
        let lenses = camera.meter.lenses
        guard let i = lenses.firstIndex(of: factor) else { return false }
        let next: CGFloat = i + 1 < lenses.count ? lenses[i + 1] : .greatestFiniteMagnitude
        return camera.meter.zoom >= factor * 0.97 && camera.meter.zoom < next * 0.97
    }

    // The Camera app's zoom capsule: the current lens shows its exact factor in yellow.
    private var zoomControl: some View {
        HStack(spacing: 4) {
            ForEach(camera.meter.lenses, id: \.self) { z in
                let on = isCurrent(z)
                Button { camera.zoom(z) } label: {
                    Text(on ? number(Double(camera.meter.zoom)) + "×" : number(Double(z)))
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(on ? .yellow : .primary)
                        .frame(width: on ? 40 : 32, height: on ? 40 : 32)
                        .background(Circle().fill(.black.opacity(on ? 0.55 : 0.3)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .glassEffect(.regular.interactive(), in: .capsule)
        .animation(.smooth(duration: 0.2), value: camera.meter.zoom)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    private var apertureIndex: Binding<Double> {
        Binding(get: { Double(apertures.firstIndex(of: camera.options.aperture) ?? 2) },
                set: { camera.options.aperture = apertures[min(apertures.count - 1, max(0, Int($0.rounded())))] })
    }

    private var apertureControl: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button { withAnimation(.smooth) { apertureOpen.toggle() } } label: {
                    Text("ƒ" + number(Double(camera.options.aperture)))
                        .font(.footnote.weight(.bold).monospacedDigit())
                        .foregroundStyle(.yellow)
                        .frame(minWidth: 44)
                }
                .buttonStyle(.glass)
                .accessibilityLabel("光圈 \(number(Double(camera.options.aperture)))")
                if apertureOpen {
                    Slider(value: apertureIndex, in: 0...Double(apertures.count - 1), step: 1) {
                        Text("光圈")
                    } minimumValueLabel: {
                        Text("1.4").font(.caption2.monospacedDigit())
                    } maximumValueLabel: {
                        Text("16").font(.caption2.monospacedDigit())
                    }
                    .tint(.yellow)
                    .padding(.horizontal, 14).frame(height: 44)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .transition(.blurReplace)
                }
            }
        }
        .padding(.horizontal, apertureOpen ? 20 : 0)
        .sensoryFeedback(.selection, trigger: camera.options.aperture)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    // MARK: Modes and shutter

    private var modes: some View {
        HStack(spacing: 28) {
            ForEach(Mode.allCases) { m in
                let chosen = camera.options.mode == m
                Button { withAnimation(.smooth) { camera.options.mode = m } } label: {
                    Text(m.rawValue)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(chosen ? .yellow : .secondary)
                        .frame(minHeight: 38).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .popoverTip(modeTip, arrowEdge: .bottom)
        .disabled(count > 0 || camera.busy)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    private var controls: some View {
        HStack {
            if camera.last == nil && camera.developing == 0 {
                PhotosPicker(selection: $picked, matching: .images) {
                    Image(systemName: "photo.badge.plus").font(.title3)
                        .frame(width: 52, height: 52)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.08)))
                }
                .accessibilityLabel("从相册导入照片修图")
            } else {
            Button { review = true } label: {
                ZStack {
                    if let data = camera.last, let thumb = thumbnail(data) {
                        Image(uiImage: thumb).resizable().scaledToFill()
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .opacity(camera.developing > 0 ? 0.5 : 1)
                    } else {
                        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.08))
                            .frame(width: 52, height: 52)
                    }
                    if camera.developing > 0 { ProgressView().controlSize(.small) }
                }
                .animation(.smooth, value: camera.last)
            }
            .buttonStyle(.plain)
            .disabled(camera.last == nil)
            .accessibilityLabel(camera.developing > 0 ? "正在处理照片" : "查看上张照片")
            }
            Spacer()
            Button(action: shutter) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                    Circle().fill(.white).frame(width: 64, height: 64).scaleEffect(camera.busy ? 0.88 : 1)
                    if camera.busy { ProgressView().tint(.black) }
                    else if count > 0 { RoundedRectangle(cornerRadius: 6).fill(.red).frame(width: 26, height: 26) }
                    else if portrait { Image(systemName: "f.cursive").font(.title3.weight(.semibold)).foregroundStyle(.black.opacity(0.7)) }
                }
                .frame(width: 84, height: 84).contentShape(Circle())
                .animation(.snappy, value: camera.busy)
            }
            .buttonStyle(.plain)
            .disabled(!enabled && count == 0)
            .accessibilityLabel(count > 0 ? "取消倒计时" : (portrait ? "拍摄人像" : "拍照"))
            Spacer()
            Button { camera.flip() } label: {
                Image(systemName: "arrow.triangle.2.circlepath").font(.title3)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.glass).buttonBorderShape(.circle)
            .disabled(!enabled || count > 0)
            .accessibilityLabel("切换前后摄像头")
        }
        .padding(.horizontal, 30)
    }

    // MARK: Settings and review (standard Form, toolbar, ShareLink)

    private var aiColour: Binding<Bool> {
        Binding(get: { camera.options.look == .auto }, set: { camera.options.look = $0 ? .auto : .clear })
    }

    private var preferences: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("AI 构图", isOn: $camera.options.ai)
                    Toggle("自动校平", isOn: $camera.options.level)
                    Toggle("AI 调色", isOn: aiColour)
                    Toggle("智能优选", isOn: $camera.options.bestShot)
                } header: {
                    Text("AI")
                } footer: {
                    Text("AI 构图会自动选择镜头与焦距，并在拍摄后裁到取景框。手动缩放后由你控制，轻点顶部的“手动”交还 AI。智能优选会连拍两到三张，按睁眼、清晰度和曝光挑选。")
                }
                Section {
                    Toggle("姿势与站位提示", isOn: $guides)
                    Toggle("网格", isOn: $grid)
                    Toggle("胶片颗粒", isOn: $camera.options.grain)
                    Toggle("同时保留原片", isOn: $camera.options.original)
                } header: {
                    Text("取景")
                }
                Section {
                    LabeledContent("场景", value: plan.scene)
                    LabeledContent("测光", value: plan.advice)
                    if let f = plan.framing { LabeledContent("取景", value: f.label) }
                    LabeledContent("焦距", value: number(Double(camera.meter.zoom)) + "×")
                    LabeledContent("感光度", value: camera.meter.iso > 0 ? "ISO \(camera.meter.iso)" : "—")
                    LabeledContent("快门", value: camera.meter.speed > 0 ? "1/\(camera.meter.speed) s" : "—")
                    LabeledContent("曝光补偿", value: String(format: "%+.1f EV", Double(camera.meter.bias)))
                    if portrait { LabeledContent("景深数据", value: camera.meter.depth ? "可用" : "改用智能分割") }
                } header: {
                    Text("当前画面")
                }
                Section {
                    PhotosPicker(selection: $picked, matching: .images) {
                        Label("从相册导入修图", systemImage: "photo.badge.plus")
                    }
                    Toggle("实况照片", isOn: $camera.options.live)
                        .disabled(camera.busy || (!camera.meter.liveSupported && !camera.options.live))
                    if !camera.meter.liveSupported { Text("当前镜头暂不支持实况").foregroundStyle(.secondary) }
                } footer: {
                    Text("导入后自动修图，可切换风光或人像，另存为静态照片。实况保留原始无声动态片段，调色和人像虚化用于封面。实况开启时暂停连拍优选、裁切与校平。")
                }
                Section {
                    systemSettings
                } footer: {
                    Text("左右滑动取景器切换拍照与人像，轻点对焦，双指缩放。取景框外的暗区是 AI 预计裁掉的部分。识别、构图和调色都在本机完成；站位建议只参考画面，请先确认周围安全。")
                }
            }
            .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { settings = false } }
            }
        }
    }

    private var systemSettings: some View {
        Button("打开系统设置") {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
    }

    private var reviewTitle: String {
        if editing || camera.developing > 0 { return "处理中" }
        if camera.importFailed { return "导入失败" }
        if camera.pendingImport { return "修图结果" }
        return camera.saveFailed ? "未保存" : (camera.saved ? "已存入照片" : "保存中")
    }

    @ViewBuilder private var retouchControls: some View {
        if camera.pendingImport, let original = camera.lastOriginal {
            VStack(spacing: 8) {
                Picker("修图方案", selection: Binding(get: { camera.editStyle }, set: { next in
                    camera.importPhoto(original, style: next, crop: camera.trimImport, tuning: draft)
                })) {
                    ForEach(EditStyle.allCases, id: \.self) { style in
                        Text(style.rawValue).tag(style)
                    }
                }.pickerStyle(.segmented)
                HStack {
                    Button {
                        withAnimation(.smooth) { adjustImport.toggle() }
                    } label: { Label("微调", systemImage: "slider.horizontal.3") }.buttonStyle(.glass)
                    Spacer()
                    Toggle("自动构图", isOn: Binding(get: { camera.trimImport }, set: { enabled in
                        camera.importPhoto(original, style: camera.editStyle, crop: enabled, tuning: draft)
                    })).fixedSize()
                }.font(.subheadline)
                if adjustImport {
                    TuneStrip(value: $draft) {
                        if draft != camera.importTune {
                            camera.importPhoto(original, style: camera.editStyle, crop: camera.trimImport, tuning: draft)
                        }
                    }
                }
            }.padding(.horizontal)
        }
    }

    private var reviewScreen: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if editing {
                    ProgressView(loadingPhoto ? "正在读取照片" : "正在分析光线、人物和构图")
                } else if camera.importFailed {
                    ContentUnavailableView("无法处理这张照片", systemImage: "photo", description: Text("请点左上角选择其他照片"))
                } else if let data = camera.last, let image = UIImage(data: data) {
                    let original = camera.lastOriginal.flatMap { UIImage(data: $0) }
                    if let player {
                        VideoPlayer(player: player).padding(.horizontal)
                    } else {
                    if !adjustImport || !camera.pendingImport { TipView(compareTip).padding(.horizontal) }
                    Image(uiImage: comparing ? (original ?? image) : image).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .onLongPressGesture(minimumDuration: 0.12, maximumDistance: 40, perform: {},
                                            onPressingChanged: { pressing in
                                                comparing = pressing
                                                if pressing { compareTip.invalidate(reason: .actionPerformed) }
                                            })
                        .sensoryFeedback(.selection, trigger: comparing)
                        .accessibilityHint("按住对比原片")
                        .padding(.horizontal)
                    }
                    if let movie = camera.lastMovie, !comparing {
                        Button {
                            if let playing = player {
                                playing.pause()
                                player = nil
                            } else {
                                let playing = AVPlayer(url: movie.url)
                                player = playing
                                playing.play()
                            }
                        } label: {
                            Label(player == nil ? "播放实况" : "查看封面", systemImage: "livephoto")
                        }.buttonStyle(.glass)
                    }
                    retouchControls
                    Label(comparing ? "原片 · 未经 AI 调色与裁切" : camera.lastSelection,
                          systemImage: comparing ? "photo" : "sparkles")
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    if camera.saveFailed {
                        Text("照片仅暂存于本次拍摄，请先保存或分享。").font(.footnote)
                        HStack {
                            systemSettings
                            Button("重试保存") { camera.retrySave() }
                        }.buttonStyle(.glass)
                    }
                    Spacer(minLength: 0)
                }
            }
            .navigationTitle(reviewTitle).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { review = false }.disabled(editing) }
                ToolbarItem(placement: .topBarLeading) {
                    PhotosPicker(selection: $picked, matching: .images) { Image(systemName: "photo.badge.plus") }
                        .accessibilityLabel("导入照片修图").disabled(editing)
                }
                if !editing, !camera.importFailed, let data = camera.last, let image = UIImage(data: data) {
                    ToolbarItem(placement: .bottomBar) {
                        ShareLink(item: Image(uiImage: image), preview: SharePreview("映光", image: Image(uiImage: image)))
                    }
                    if camera.pendingImport {
                        ToolbarSpacer(.flexible, placement: .bottomBar)
                        ToolbarItem(placement: .bottomBar) {
                            Button("存储为新照片") { camera.saveImport() }.buttonStyle(.glassProminent)
                        }
                    }
                }
            }
        }
    }

    private func thumbnail(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 160
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    private func shutter() {
        if count > 0 { cancelTimer(); return }
        guard enabled else { return }
        if camera.saveFailed { replace = true; return }
        startTimer()
    }
    private func cancelTimer() { timerTask?.cancel(); count = 0 }
    private func startTimer() {
        timerTask = Task { @MainActor in
            count = timer
            while count > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                withAnimation { count -= 1 }
            }
            guard phase == .active && !review && !settings && !Task.isCancelled else { return }
            camera.shoot()
            shots += 1
            flash = true
            try? await Task.sleep(for: .milliseconds(110))
            flash = false
        }
    }
}

struct Feed: View {
    @ObservedObject var finder: Finder
    var body: some View {
        if let frame = finder.frame {
            Image(decorative: frame, scale: 1).resizable().aspectRatio(contentMode: .fill)
        }
    }
}

// Camera-app conventions: white grid and crop frame, yellow for subject and level.
struct Overlay: View {
    let plan: Plan
    let grid: Bool
    let guides: Bool
    let ai: Bool
    let roll: Double?
    let level: Bool
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            func rect(_ r: CGRect) -> CGRect { r.applying(CGAffineTransform(scaleX: w, y: h)) }
            let crop = ai ? plan.aiCrop : CGRect(x: 0, y: 0, width: 1, height: 1)
            let frame = rect(crop)
            if crop.width < 1 {
                var border = Path(CGRect(origin: .zero, size: size))
                border.addRect(frame)
                ctx.fill(border, with: .color(.black.opacity(0.5)), style: FillStyle(eoFill: true))
                ctx.stroke(Path(frame), with: .color(.white.opacity(0.8)), lineWidth: 0.75)
            }
            if grid {
                var lines = Path()
                for n in [CGFloat(1) / 3, CGFloat(2) / 3] {
                    lines.move(to: CGPoint(x: frame.minX + frame.width * n, y: frame.minY))
                    lines.addLine(to: CGPoint(x: frame.minX + frame.width * n, y: frame.maxY))
                    lines.move(to: CGPoint(x: frame.minX, y: frame.minY + frame.height * n))
                    lines.addLine(to: CGPoint(x: frame.maxX, y: frame.minY + frame.height * n))
                }
                ctx.stroke(lines, with: .color(.white.opacity(0.35)), lineWidth: 0.5)
            }
            if guides, let f = plan.framing, let line = f.line, let aim = f.aim {
                let onTarget = abs(line - aim) < 0.055
                let y = aim*h
                var marks = Path()
                for x in [frame.minX+8,frame.maxX-36] {
                    marks.move(to: CGPoint(x: x, y: y))
                    marks.addLine(to: CGPoint(x: x+28, y: y))
                }
                ctx.stroke(marks, with: .color(onTarget ? .yellow : .white), lineWidth: 2)
                if !onTarget {
                    var indicator = Path()
                    indicator.move(to: CGPoint(x: frame.midX-20, y: line*h))
                    indicator.addLine(to: CGPoint(x: frame.midX+20, y: line*h))
                    ctx.stroke(indicator, with: .color(.yellow), lineWidth: 1.5)
                }
            }
            if guides, let s = plan.subject, plan.framing?.zoomable ?? true {
                let box = rect(s.box).insetBy(dx: -6, dy: -6)
                var corners = Path()
                for x in [box.minX, box.maxX] {
                    for y in [box.minY, box.maxY] {
                        corners.move(to: CGPoint(x: x + (x == box.minX ? 10 : -10), y: y))
                        corners.addLine(to: CGPoint(x: x, y: y))
                        corners.addLine(to: CGPoint(x: x, y: y + (y == box.minY ? 10 : -10)))
                    }
                }
                ctx.stroke(corners, with: .color(.yellow), lineWidth: 1)
            }
            // Level: shows while the phone is slightly off level, or with the grid on; yellow when level.
            if let roll, abs(roll) < 0.14, grid || abs(roll) * 180 / .pi >= 0.6 {
                let c = CGPoint(x: w / 2, y: h / 2)
                let steady = abs(roll) * 180 / .pi < 0.6
                let color: Color = steady ? .yellow : .white
                var reference = Path()
                reference.move(to: CGPoint(x: c.x - 64, y: c.y)); reference.addLine(to: CGPoint(x: c.x - 40, y: c.y))
                reference.move(to: CGPoint(x: c.x + 40, y: c.y)); reference.addLine(to: CGPoint(x: c.x + 64, y: c.y))
                ctx.stroke(reference, with: .color(color), lineWidth: 1)
                let a = CGFloat(steady ? 0 : -roll), dx = 32 * cos(a), dy = 32 * sin(a)
                var tilt = Path()
                tilt.move(to: CGPoint(x: c.x - dx, y: c.y - dy)); tilt.addLine(to: CGPoint(x: c.x + dx, y: c.y + dy))
                ctx.stroke(tilt, with: .color(level && !steady ? .yellow.opacity(0.8) : color), lineWidth: 1)
            }
        }
    }
}
