import SwiftUI
import AVFoundation
import AVKit
import Photos
import ImageIO

@main
struct LumaApp: App {
    var body: some Scene { WindowGroup { CameraScreen().preferredColorScheme(.dark) } }
}

// Quiet palette: black paper, warm white ink at three strengths, one vermilion mark.
enum Ink {
    static let paper = Color(red: 0.035, green: 0.035, blue: 0.035)
    static let text = Color(red: 0.95, green: 0.94, blue: 0.91)
    static let dim = Color(red: 0.95, green: 0.94, blue: 0.91).opacity(0.46)
    static let faint = Color(red: 0.95, green: 0.94, blue: 0.91).opacity(0.2)
    static let mark = Color(red: 0.84, green: 0.27, blue: 0.16)
}

extension Font {
    static func word(_ size: CGFloat = 12) -> Font { .system(size: size, weight: .light) }
    static func figure(_ size: CGFloat = 15) -> Font { .system(size: size, weight: .light, design: .serif) }
    static func readout(_ size: CGFloat = 10) -> Font { .system(size: size, weight: .regular, design: .monospaced) }
}

let apertures: [Float] = [1.4, 2, 2.8, 4, 5.6, 8, 11, 16]

private func number(_ v: Double) -> String {
    if v < 1 { return String(format: ".%.0f", v * 10) }
    return v.rounded() == v ? String(format: "%.0f", v) : String(format: "%.1f", v)
}

struct CameraScreen: View {
    @StateObject private var camera = Capture()
    @Environment(\.scenePhase) private var phase
    @State private var settings = false
    @State private var review = false
    @State private var grid = false
    @State private var guides = true
    @State private var pose = 0
    @State private var timer = 0
    @State private var count = 0
    @State private var timerTask: Task<Void, Never>?
    @State private var lastTap: CGPoint?
    @State private var flash = false
    @State private var replace = false
    @State private var zoomBase: CGFloat?
    @State private var shots = 0
    @State private var comparing = false
    @AppStorage("introSeen") private var introSeen = false
    private var plan: Plan { camera.meter.plan }
    private var portrait: Bool { camera.options.mode == .portrait }
    private var enabled: Bool { camera.ready && !camera.busy && !settings && !review && !replace && phase == .active }
    private var settled: Bool { camera.options.ai && camera.meter.director == .ai && plan.framing != nil && !plan.moving }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            VStack(spacing: 0) {
                header.frame(height: 46)
                finder.frame(width: w, height: w * 4 / 3)
                readout.frame(height: 26).padding(.horizontal, 16)
                Spacer(minLength: 0)
                hintLine.frame(height: 40).padding(.horizontal, 28)
                Spacer(minLength: 0)
                Group { if portrait { apertureScale } else { lensScale } }.frame(height: 34)
                modes.frame(height: 34)
                controls.frame(height: 92).padding(.bottom, 4)
            }
            .background(Ink.paper.ignoresSafeArea())
        }
        .foregroundStyle(Ink.text)
        .tint(Ink.text)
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
        .sensoryFeedback(.selection, trigger: camera.options.mode)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.6), trigger: settled)
        .sensoryFeedback(.impact(weight: .medium), trigger: shots)
        .task(id: camera.notice) {
            if camera.notice != nil {
                try? await Task.sleep(for: .seconds(2.4))
                if !Task.isCancelled { camera.notice = nil }
            }
        }
        .sheet(isPresented: $settings) { preferences.presentationDetents([.medium, .large]) }
        .sheet(isPresented: $review) { reviewScreen }
        .confirmationDialog("上张照片未保存，继续拍摄会替换它", isPresented: $replace, titleVisibility: .visible) {
            Button("查看上张照片") { review = true }
            Button("继续拍摄", role: .destructive) { startTimer() }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: Header: three words and a mark

    private func word(_ title: String, on: Bool) -> some View {
        Text(title).font(.word(12)).tracking(2.5)
            .foregroundStyle(on ? Ink.text : Ink.dim)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }

    private var aiTitle: String {
        switch camera.meter.director {
        case .off: return "AI 关"
        case .user: return "手动"
        case .ai: return plan.framing.map { "AI · " + $0.label } ?? "AI"
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Button { camera.options.flash.toggle() } label: {
                word(camera.options.flash && camera.meter.flash ? "闪光 自动" : "闪光 关", on: camera.options.flash)
            }
            .disabled(!camera.meter.flash)
            Spacer(minLength: 0)
            Button {
                switch camera.meter.director {
                case .user: camera.resumeAI()
                case .off: camera.options.ai = true
                case .ai: settings = true
                }
            } label: {
                HStack(spacing: 7) {
                    Circle().fill(camera.meter.director == .ai ? Ink.mark : Ink.faint).frame(width: 5, height: 5)
                    Text(aiTitle).font(.word(12)).tracking(2.5).lineLimit(1).minimumScaleFactor(0.75)
                }
                .foregroundStyle(camera.meter.director == .ai ? Ink.text : Ink.dim)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(camera.meter.director == .user ? "手动变焦，轻点交给 AI" : aiTitle)
            Spacer(minLength: 0)
            Button { timer = timer == 0 ? 3 : (timer == 3 ? 10 : 0) } label: {
                word(timer == 0 ? "定时" : "定时 \(timer)", on: timer > 0)
            }
            Button { settings = true } label: { word("设定", on: false) }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .disabled(count > 0)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    // MARK: Viewfinder

    private var finder: some View {
        GeometryReader { g in
            ZStack {
                Color.black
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
                        guard abs(v.translation.width) > 80, abs(v.translation.height) < 70, count == 0 else { return }
                        camera.options.mode = v.translation.width < 0 ? .portrait : .photo
                    })
                if camera.ready {
                    Overlay(plan: plan, grid: grid, guides: guides, ai: camera.options.ai,
                            roll: camera.meter.roll, level: camera.options.level)
                        .allowsHitTesting(false)
                        .animation(.easeInOut(duration: 0.4), value: plan.aiCrop)
                    if let tap = lastTap {
                        Rectangle().stroke(Ink.text.opacity(0.85), lineWidth: 0.6)
                            .frame(width: 58, height: 58).position(tap).allowsHitTesting(false)
                            .transition(.opacity)
                            .task(id: tap) {
                                try? await Task.sleep(for: .seconds(1))
                                if !Task.isCancelled { lastTap = nil }
                            }
                    }
                    if count > 0 {
                        Text("\(count)").font(.system(size: 120, weight: .ultraLight, design: .serif))
                            .contentTransition(.numericText(countsDown: true))
                            .shadow(color: .black.opacity(0.4), radius: 14)
                    }
                } else if let problem = camera.problem {
                    VStack(spacing: 22) {
                        Text(problem).font(.word(14)).tracking(1).multilineTextAlignment(.center).foregroundStyle(Ink.dim)
                        HStack(spacing: 28) {
                            Button("重试") { camera.activate(true) }
                            systemSettings
                        }.font(.word(13)).tracking(2).buttonStyle(.plain)
                    }.padding(32)
                } else {
                    ProgressView().tint(Ink.dim)
                }
                if let notice = camera.notice {
                    Text(notice).font(.word(13)).tracking(1.5)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Color.black.opacity(0.62))
                        .transition(.opacity)
                }
                if !introSeen && camera.ready && count == 0 {
                    intro.transition(.opacity)
                }
                if flash { Color.black.opacity(0.7).allowsHitTesting(false) }
            }
            .animation(.easeInOut(duration: 0.25), value: camera.notice)
            .animation(.easeInOut(duration: 0.35), value: introSeen)
        }
    }

    // First launch only: the four gestures, set like a colophon. One tap and it is gone.
    private var intro: some View {
        Button { introSeen = true } label: {
            VStack(alignment: .leading, spacing: 14) {
                Text("映光").font(.figure(22)).tracking(6)
                VStack(alignment: .leading, spacing: 9) {
                    Text("左右滑动　切换拍照与人像")
                    Text("双指缩放　由你掌控焦距")
                    Text("轻点「手动」　交还 AI 构图")
                    Text("查看照片时按住　对比原片")
                }
                .font(.word(13)).tracking(1.5)
                Text("轻点开始").font(.word(11)).tracking(4).foregroundStyle(Ink.dim).padding(.top, 6)
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // A camera's readout window: scene on the left, exposure on the right.
    private var readout: some View {
        HStack {
            Text(plan.light == nil ? plan.scene : plan.scene + "  " + plan.advice)
                .lineLimit(1)
            Spacer(minLength: 12)
            if camera.meter.iso > 0 {
                Text("ISO \(camera.meter.iso)   1/\(max(1, camera.meter.speed))   " + String(format: "%+.1f", Double(camera.meter.bias)))
            }
        }
        .font(.readout(10)).tracking(0.5)
        .foregroundStyle(Ink.dim)
        .opacity(camera.fullscreen || !camera.ready ? 0 : 1)
    }

    // What the person can still do that the AI cannot: move, step back, pose.
    private var hint: String {
        if let f = plan.framing, camera.options.ai {
            let outside = f.view.minX < -0.08 || f.view.maxX > 1.08 || f.view.minY < -0.08 || f.view.maxY > 1.08
            if outside && camera.meter.zoom <= camera.meter.minZoom * 1.03 { return "后退一步，画面装不下" }
            if plan.moving { return "动态抓拍，AI 暂不裁切" }
            if camera.meter.director == .ai { return "取景已就位" }
        }
        if portrait && plan.subject == nil { return "让人物或主体进入画面" }
        return plan.direction
    }

    private var hintLine: some View {
        Button { pose += 1 } label: {
            VStack(spacing: 5) {
                Text(hint).font(.word(14)).tracking(1.5)
                if guides && plan.people > 0 {
                    Text(plan.poses[pose % plan.poses.count]).font(.word(11)).tracking(1).foregroundStyle(Ink.dim)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(camera.ready && guides && !camera.fullscreen ? 1 : 0)
        .animation(.easeInOut(duration: 0.3), value: hint)
        .accessibilityHint("切换姿势建议")
    }

    // MARK: Scales

    private func isCurrent(_ factor: CGFloat) -> Bool {
        let lenses = camera.meter.lenses
        guard let i = lenses.firstIndex(of: factor) else { return false }
        let next: CGFloat = i + 1 < lenses.count ? lenses[i + 1] : .greatestFiniteMagnitude
        return camera.meter.zoom >= factor * 0.97 && camera.meter.zoom < next * 0.97
    }

    private func tick(_ title: String, on: Bool, marked: Bool = false) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.figure(on ? 16 : 14)).monospacedDigit()
                .foregroundStyle(on ? Ink.text : Ink.dim)
            Rectangle().fill(marked ? Ink.mark : Ink.text).frame(width: on ? 10 : 0, height: 0.8)
        }
        .frame(minWidth: 44, minHeight: 34)
        .contentShape(Rectangle())
    }

    private var lensScale: some View {
        HStack(spacing: 8) {
            ForEach(camera.meter.lenses, id: \.self) { z in
                let on = isCurrent(z)
                Button { camera.zoom(z) } label: {
                    tick(on ? number(Double(camera.meter.zoom)) + "×" : number(Double(z)), on: on,
                         marked: on && camera.meter.director == .ai)
                }
            }
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.2), value: camera.meter.zoom)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    private var apertureScale: some View {
        HStack(spacing: 2) {
            Text("ƒ").font(.figure(14)).italic().foregroundStyle(Ink.dim).padding(.trailing, 6)
            ForEach(apertures, id: \.self) { a in
                let on = camera.options.aperture == a
                Button { camera.options.aperture = a } label: { tick(number(Double(a)), on: on) }
            }
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: camera.options.aperture)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    private var modes: some View {
        HStack(spacing: 34) {
            ForEach(Mode.allCases) { m in
                let chosen = camera.options.mode == m
                Button { withAnimation(.easeInOut(duration: 0.25)) { camera.options.mode = m } } label: {
                    Text(m.rawValue).font(.word(13)).tracking(5)
                        .foregroundStyle(chosen ? Ink.text : Ink.faint)
                        .frame(minHeight: 34).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .disabled(count > 0 || camera.busy)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    // MARK: Shutter row

    private var controls: some View {
        HStack {
            Button { review = true } label: {
                ZStack {
                    if let data = camera.last, let thumb = thumbnail(data) {
                        Image(uiImage: thumb).resizable().scaledToFill()
                            .frame(width: 42, height: 42).clipped()
                            .overlay(Rectangle().stroke(Ink.faint, lineWidth: 0.6))
                            .opacity(camera.developing > 0 ? 0.45 : 1)
                    }
                    if camera.developing > 0 {
                        // Developing: a hairline that fills like a slow fuse.
                        Developing().frame(width: 42, height: 42)
                    }
                }
                .frame(width: 42, height: 42)
                .animation(.easeInOut(duration: 0.3), value: camera.last)
            }
            .disabled(camera.last == nil)
            .accessibilityLabel("查看上张照片")
            Spacer()
            Button(action: shutter) {
                ZStack {
                    Circle().stroke(Ink.text, lineWidth: 1).frame(width: 72, height: 72)
                    Circle().fill(Ink.text).frame(width: 60, height: 60).scaleEffect(camera.busy ? 0.9 : 1)
                    if portrait && !camera.busy && count == 0 { Circle().fill(Ink.mark).frame(width: 7, height: 7) }
                    if camera.busy { ProgressView().tint(Ink.paper) }
                    else if count > 0 { Rectangle().fill(Ink.paper).frame(width: 18, height: 18) }
                }
                .frame(width: 80, height: 80).contentShape(Circle())
                .animation(.easeInOut(duration: 0.2), value: camera.busy)
            }
            .disabled(!enabled && count == 0)
            .accessibilityLabel(count > 0 ? "取消倒计时" : (portrait ? "拍摄人像" : "拍照"))
            Spacer()
            Button { camera.flip() } label: {
                Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 19, weight: .ultraLight))
                    .foregroundStyle(Ink.dim).frame(width: 42, height: 42).contentShape(Rectangle())
            }
            .disabled(!enabled || count > 0)
            .accessibilityLabel("切换前后摄像头")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 36)
    }

    // MARK: Settings and review

    private var aiColour: Binding<Bool> {
        Binding(get: { camera.options.look == .auto }, set: { camera.options.look = $0 ? .auto : .clear })
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.word(11)).foregroundStyle(Ink.dim).lineSpacing(3)
    }

    // Settings as a page of type: hairline rows, 开 / 关 in words, no cards or pills.
    private func row(_ title: String, _ value: Binding<Bool>, note: String? = nil) -> some View {
        Button { value.wrappedValue.toggle() } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title).font(.word(15)).tracking(1)
                    Spacer()
                    HStack(spacing: 6) {
                        Text(value.wrappedValue ? "开" : "关").font(.word(13)).tracking(2)
                        Circle().fill(value.wrappedValue ? Ink.text : Color.clear)
                            .overlay(Circle().stroke(Ink.dim, lineWidth: 0.6)).frame(width: 6, height: 6)
                    }
                    .foregroundStyle(value.wrappedValue ? Ink.text : Ink.dim)
                }
                if let note { caption(note) }
            }
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(value.wrappedValue ? "开" : "关")
    }

    private func fact(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.word(13)).tracking(1).foregroundStyle(Ink.dim)
            Spacer()
            Text(value).font(.readout(11)).foregroundStyle(Ink.text)
        }
        .padding(.vertical, 9)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.word(11)).tracking(4).foregroundStyle(Ink.dim).padding(.top, 30).padding(.bottom, 4)
            Divider().overlay(Ink.faint)
            content()
        }
    }

    private var preferences: some View {
        VStack(spacing: 0) {
            HStack {
                Text("设定").font(.word(13)).tracking(5)
                Spacer()
                Button("完成") { settings = false }.font(.word(13)).tracking(3).buttonStyle(.plain)
            }
            .padding(.horizontal, 26).frame(height: 56)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    section("AI") {
                        row("AI 构图", $camera.options.ai, note: "自动选择镜头与焦距，拍摄后裁到取景框。手动缩放后由你控制，轻点顶部的“手动”交还 AI。")
                        Divider().overlay(Ink.faint)
                        row("自动校平", $camera.options.level)
                        Divider().overlay(Ink.faint)
                        row("AI 调色", aiColour)
                        Divider().overlay(Ink.faint)
                        row("智能优选", $camera.options.bestShot)
                    }
                    section("取景") {
                        row("姿势与站位提示", $guides)
                        Divider().overlay(Ink.faint)
                        row("九宫格", $grid)
                        Divider().overlay(Ink.faint)
                        row("胶片颗粒", $camera.options.grain)
                        Divider().overlay(Ink.faint)
                        row("同时保留原片", $camera.options.original)
                    }
                    section("此刻") {
                        fact("场景", plan.scene)
                        fact("测光", plan.advice)
                        if let f = plan.framing { fact("取景", f.label) }
                        fact("焦距", number(Double(camera.meter.zoom)) + "×")
                        if portrait { fact("景深数据", camera.meter.depth ? "可用" : "改用智能分割") }
                    }
                    section("说明") {
                        caption("左右滑动取景器切换拍照与人像。轻点对焦，双指缩放。取景框外的暗区是 AI 预计裁掉的部分。识别、构图和调色都在本机完成，站位建议只参考画面，请先确认周围安全。")
                            .padding(.vertical, 14)
                        systemSettings.font(.word(13)).tracking(2).buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 26).padding(.bottom, 40)
            }
        }
        .foregroundStyle(Ink.text)
        .presentationBackground(Ink.paper)
        .presentationCornerRadius(14)
    }

    private var systemSettings: some View {
        Button("系统设置") {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
    }

    private var reviewScreen: some View {
        VStack(spacing: 0) {
            HStack {
                Text(camera.saveFailed ? "未保存" : (camera.saved ? "已存入照片" : "保存中")).font(.word(13)).tracking(4)
                    .foregroundStyle(camera.saveFailed ? Ink.mark : Ink.text)
                Spacer()
                Button("完成") { review = false }.font(.word(13)).tracking(3)
            }
            .padding(.horizontal, 26).frame(height: 56)
            if let data = camera.last, let image = UIImage(data: data) {
                let original = camera.lastOriginal.flatMap { UIImage(data: $0) }
                Spacer(minLength: 0)
                Image(uiImage: comparing ? (original ?? image) : image).resizable().scaledToFit()
                    .onLongPressGesture(minimumDuration: 0.12, maximumDistance: 40, perform: {},
                                        onPressingChanged: { comparing = $0 })
                    .sensoryFeedback(.selection, trigger: comparing)
                    .accessibilityHint("按住对比原片")
                VStack(spacing: 10) {
                    Text(comparing ? "原片 · 未经 AI 调色与裁切" : "按住照片　对比原片")
                        .font(.word(12)).tracking(2).foregroundStyle(comparing ? Ink.text : Ink.dim)
                    Text(camera.lastSelection).font(.readout(10)).foregroundStyle(Ink.dim)
                        .multilineTextAlignment(.center)
                    if camera.saveFailed {
                        Text("照片仅暂存于本次拍摄，请先保存或分享").font(.word(12)).foregroundStyle(Ink.dim)
                        HStack(spacing: 28) {
                            systemSettings
                            Button("重试保存") { camera.retrySave() }
                        }.font(.word(13)).tracking(2)
                    }
                    ShareLink(item: Image(uiImage: image), preview: SharePreview("映光", image: Image(uiImage: image))) {
                        Text("分享").font(.word(13)).tracking(4).frame(minWidth: 60, minHeight: 40)
                    }
                }
                .padding(.horizontal, 24).padding(.top, 18)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Ink.text)
        .presentationBackground(Ink.paper)
        .presentationCornerRadius(14)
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

struct Developing: View {
    @State private var phase: CGFloat = 0
    var body: some View {
        GeometryReader { g in
            Rectangle().fill(Ink.text).frame(width: g.size.width * phase, height: 0.8)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .onAppear { withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { phase = 1 } }
        .accessibilityLabel("正在处理照片")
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

// Hairlines only: the crop frame, a grid inside it, corner ticks on the subject, a level.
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
            let ink = Color(red: 0.95, green: 0.94, blue: 0.91)
            func rect(_ r: CGRect) -> CGRect { r.applying(CGAffineTransform(scaleX: w, y: h)) }
            let crop = ai ? plan.aiCrop : CGRect(x: 0, y: 0, width: 1, height: 1)
            let frame = rect(crop)
            if crop.width < 1 {
                var border = Path(CGRect(origin: .zero, size: size))
                border.addRect(frame)
                ctx.fill(border, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
                ctx.stroke(Path(frame), with: .color(ink.opacity(0.7)), lineWidth: 0.5)
            }
            if grid {
                var lines = Path()
                for n in [CGFloat(1) / 3, CGFloat(2) / 3] {
                    lines.move(to: CGPoint(x: frame.minX + frame.width * n, y: frame.minY))
                    lines.addLine(to: CGPoint(x: frame.minX + frame.width * n, y: frame.maxY))
                    lines.move(to: CGPoint(x: frame.minX, y: frame.minY + frame.height * n))
                    lines.addLine(to: CGPoint(x: frame.maxX, y: frame.minY + frame.height * n))
                }
                ctx.stroke(lines, with: .color(ink.opacity(0.28)), lineWidth: 0.4)
            }
            // Corner ticks mark a subject; a landscape frame has none worth marking.
            if guides, let s = plan.subject, plan.framing?.zoomable ?? true {
                let box = rect(s.box).insetBy(dx: -6, dy: -6)
                var corners = Path()
                for x in [box.minX, box.maxX] {
                    for y in [box.minY, box.maxY] {
                        corners.move(to: CGPoint(x: x + (x == box.minX ? 8 : -8), y: y))
                        corners.addLine(to: CGPoint(x: x, y: y))
                        corners.addLine(to: CGPoint(x: x, y: y + (y == box.minY ? 8 : -8)))
                    }
                }
                ctx.stroke(corners, with: .color(ink.opacity(0.85)), lineWidth: 0.7)
            }
            // Level: a short broken line; the middle segment tilts with the phone. It shows only
            // while the phone is slightly off level (or with the grid on), then gets out of the way.
            if let roll, abs(roll) < 0.14, grid || abs(roll) * 180 / .pi >= 0.6 {
                let c = CGPoint(x: w / 2, y: h / 2)
                let steady = abs(roll) * 180 / .pi < 0.6
                var reference = Path()
                reference.move(to: CGPoint(x: c.x - 62, y: c.y)); reference.addLine(to: CGPoint(x: c.x - 38, y: c.y))
                reference.move(to: CGPoint(x: c.x + 38, y: c.y)); reference.addLine(to: CGPoint(x: c.x + 62, y: c.y))
                ctx.stroke(reference, with: .color(ink.opacity(steady ? 0.9 : 0.5)), lineWidth: 0.6)
                let a = CGFloat(steady ? 0 : -roll), dx = 30 * cos(a), dy = 30 * sin(a)
                var tilt = Path()
                tilt.move(to: CGPoint(x: c.x - dx, y: c.y - dy)); tilt.addLine(to: CGPoint(x: c.x + dx, y: c.y + dy))
                ctx.stroke(tilt, with: .color(ink.opacity(steady ? 0.9 : (level ? 0.6 : 0.9))), lineWidth: 0.6)
            }
        }
    }
}
