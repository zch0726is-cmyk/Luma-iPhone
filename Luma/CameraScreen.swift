import SwiftUI
import AVFoundation
import AVKit
import Photos
import ImageIO

@main
struct LumaApp: App {
    var body: some Scene { WindowGroup { CameraScreen().preferredColorScheme(.dark) } }
}

let gold = Color(red: 1, green: 0.81, blue: 0.37)
let apertures: [Float] = [1.4, 2, 2.8, 4, 5.6, 8, 11, 16]

struct CameraScreen: View {
    @StateObject private var camera = Capture()
    @Environment(\.scenePhase) private var phase
    @Namespace private var glass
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
    @State private var apertureOpen = false
    @State private var shots = 0
    private var plan: Plan { camera.meter.plan }
    private var portrait: Bool { camera.options.mode == .portrait }
    private var enabled: Bool { camera.ready && !camera.busy && !settings && !review && !replace && phase == .active }
    private var settled: Bool { camera.options.ai && camera.meter.director == .ai && plan.framing != nil && !plan.moving }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = w * 4 / 3
            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()
                VStack(spacing: 0) {
                    Color.clear.frame(height: 52)
                    finder.frame(width: w, height: h)
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    Spacer(minLength: 0)
                    lensRow.frame(height: 48)
                    modes.frame(height: 40)
                    controls.frame(height: 96).padding(.bottom, 6)
                }
                header.frame(height: 52)
            }
        }
        .statusBarHidden()
        .onCameraCaptureEvent(isEnabled: enabled) { event in
            if event.phase == .ended { shutter() }
        }
        .onAppear { if phase == .active { camera.activate(true) } }
        .onChange(of: phase) { _, newValue in
            if newValue != .active { cancelTimer() }
            camera.activate(newValue == .active)
        }
        .onChange(of: plan.scene) { _, _ in pose = 0 }
        .onChange(of: camera.options.mode) { _, _ in apertureOpen = false }
        .sensoryFeedback(.selection, trigger: camera.options.mode)
        .sensoryFeedback(.impact(weight: .light), trigger: settled)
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

    // MARK: Top bar

    private var header: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button { camera.options.flash.toggle() } label: {
                    Image(systemName: camera.options.flash && camera.meter.flash ? "bolt.badge.a.fill" : "bolt.slash.fill")
                        .foregroundStyle(camera.options.flash && camera.meter.flash ? gold : .white)
                        .frame(width: 40, height: 40)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(!camera.meter.flash).accessibilityLabel("自动闪光灯")
                Spacer(minLength: 0)
                aiPill
                Spacer(minLength: 0)
                Button { timer = timer == 0 ? 3 : (timer == 3 ? 10 : 0) } label: {
                    Group {
                        if timer > 0 { Text("\(timer)s").font(.subheadline.bold()).foregroundStyle(gold) }
                        else { Image(systemName: "timer") }
                    }.frame(width: 40, height: 40)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("定时拍照 \(timer) 秒")
                Button { settings = true } label: {
                    Image(systemName: "slider.horizontal.3").frame(width: 40, height: 40)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("拍摄设置")
            }
        }
        .buttonStyle(.plain).foregroundStyle(.white)
        .padding(.horizontal, 14)
        .disabled(count > 0).opacity(camera.fullscreen ? 0 : 1)
    }

    private var aiTitle: String {
        switch camera.meter.director {
        case .off: return "AI 构图已关"
        case .user: return "手动 · 轻点交给 AI"
        case .ai:
            guard let f = plan.framing else { return "AI 构图" }
            return "AI · " + f.label
        }
    }

    private var aiPill: some View {
        Button {
            switch camera.meter.director {
            case .user: camera.resumeAI()
            case .off: camera.options.ai = true
            case .ai: settings = true
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: camera.meter.director == .user ? "hand.point.up.left" : "sparkles")
                    .symbolEffect(.pulse, isActive: camera.meter.director == .ai && plan.framing == nil && camera.ready)
                Text(aiTitle).font(.footnote.weight(.semibold)).lineLimit(1)
            }
            .foregroundStyle(camera.meter.director == .ai ? gold : .white)
            .padding(.horizontal, 14).frame(height: 40)
        }
        .glassEffect(.regular.tint(camera.meter.director == .ai ? gold.opacity(0.18) : .clear).interactive(), in: .capsule)
        .accessibilityLabel(aiTitle)
    }

    // MARK: Viewfinder

    private var finder: some View {
        GeometryReader { g in
            ZStack {
                Color(white: 0.08)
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
                    Overlay(plan: plan, grid: grid, guides: guides, ai: camera.options.ai, roll: camera.meter.roll,
                            level: camera.options.level)
                        .allowsHitTesting(false)
                        .animation(.smooth(duration: 0.35), value: plan.aiCrop)
                    if let tap = lastTap {
                        RoundedRectangle(cornerRadius: 10).stroke(gold, lineWidth: 1.5)
                            .frame(width: 66, height: 66).position(tap).allowsHitTesting(false)
                            .task(id: tap) {
                                try? await Task.sleep(for: .seconds(1))
                                if !Task.isCancelled { lastTap = nil }
                            }
                    }
                    if !camera.fullscreen {
                        VStack(spacing: 10) {
                            HStack(spacing: 8) {
                                sceneChip
                                Spacer(minLength: 0)
                            }
                            Spacer(minLength: 0)
                            if guides { coaching }
                        }.padding(12)
                    }
                    if count > 0 {
                        Text("\(count)").font(.system(size: 104, weight: .thin, design: .rounded))
                            .contentTransition(.numericText(countsDown: true)).shadow(radius: 12)
                    }
                } else if let problem = camera.problem {
                    VStack(spacing: 18) {
                        Image(systemName: "camera.fill").font(.largeTitle)
                        Text(problem).multilineTextAlignment(.center)
                        Button("重试") { camera.activate(true) }.buttonStyle(.glass)
                        systemSettings
                    }.padding()
                } else { ProgressView() }
                if let notice = camera.notice {
                    Text(notice).font(.callout.weight(.medium)).padding(.horizontal, 18).padding(.vertical, 12)
                        .glassEffect(.regular, in: .capsule)
                        .transition(.scale.combined(with: .opacity))
                }
                if flash { Color.black.opacity(0.7).allowsHitTesting(false) }
            }
            .animation(.smooth, value: camera.notice)
        }
    }

    private var sceneChip: some View {
        HStack(spacing: 5) {
            Image(systemName: portrait ? "person.crop.circle" : "camera.aperture")
            Text(plan.light == nil ? plan.scene : plan.scene + " · " + plan.advice)
        }
        .font(.caption.weight(.semibold)).foregroundStyle(.white)
        .padding(.horizontal, 10).frame(height: 28)
        .glassEffect(.clear, in: .capsule)
    }

    // What the person can still do that the AI cannot: move, step back, pose.
    private var hint: String {
        if let f = plan.framing, camera.options.ai {
            let outside = f.view.minX < -0.08 || f.view.maxX > 1.08 || f.view.minY < -0.08 || f.view.maxY > 1.08
            if outside && camera.meter.zoom <= camera.meter.minZoom * 1.03 { return "后退一步，画面装不下" }
            if plan.moving { return "动态抓拍，AI 暂不裁切" }
            if camera.meter.director == .ai { return "AI 已构图 · " + f.label }
        }
        if portrait && plan.subject == nil { return "人像模式：让人物或主体进入画面" }
        return plan.direction
    }

    private var coaching: some View {
        Button { pose += 1 } label: {
            HStack(spacing: 12) {
                Image(systemName: settled ? "checkmark.circle.fill" : (plan.people > 0 ? "figure.stand" : "viewfinder"))
                    .foregroundStyle(gold).font(.title2)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 3) {
                    Text(hint).font(.subheadline.weight(.semibold))
                    Text(plan.poses[pose % plan.poses.count]).font(.caption).foregroundStyle(.white.opacity(0.85))
                }.minimumScaleFactor(0.75).lineLimit(2)
                Spacer(minLength: 0)
                Image(systemName: "arrow.triangle.2.circlepath").font(.footnote).foregroundStyle(.white.opacity(0.7))
            }
            .foregroundStyle(.white)
            .padding(.vertical, 10).padding(.horizontal, 14)
            .glassEffect(.clear.interactive(), in: .rect(cornerRadius: 22))
        }.buttonStyle(.plain).accessibilityHint("切换姿势建议")
    }

    // MARK: Lenses and aperture

    private func lensTitle(_ factor: CGFloat, selected: Bool) -> String {
        let value = Double(selected ? camera.meter.zoom : factor)
        let number = value.rounded() == value ? String(format: "%.0f", value) : String(format: "%.1f", value)
        return selected ? number + "×" : number
    }

    private func isCurrent(_ factor: CGFloat) -> Bool {
        let lenses = camera.meter.lenses
        let zoom = camera.meter.zoom
        guard let i = lenses.firstIndex(of: factor) else { return false }
        let next: CGFloat = i + 1 < lenses.count ? lenses[i + 1] : .greatestFiniteMagnitude
        return zoom >= factor * 0.97 && zoom < next * 0.97
    }

    private var lensRow: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                if portrait {
                    if apertureOpen { apertureSlider } else { apertureChip }
                }
                if !apertureOpen {
                    HStack(spacing: 2) {
                        ForEach(camera.meter.lenses, id: \.self) { z in
                            let selected = isCurrent(z)
                            Button { camera.zoom(z) } label: {
                                Text(lensTitle(z, selected: selected))
                                    .font(.footnote.weight(.bold).monospacedDigit())
                                    .foregroundStyle(selected ? gold : .white)
                                    .frame(minWidth: 38, minHeight: 36)
                                    .background(Color.white.opacity(selected ? 0.14 : 0), in: Capsule())
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("lenses", in: glass)
                }
            }
        }
        .animation(.bouncy(duration: 0.35), value: apertureOpen)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    private var apertureChip: some View {
        Button { apertureOpen = true } label: {
            Text(String(format: "ƒ%.1f", Double(camera.options.aperture)).replacingOccurrences(of: ".0", with: ""))
                .font(.footnote.weight(.bold).monospacedDigit()).foregroundStyle(gold)
                .frame(width: 56, height: 42)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .glassEffectID("aperture", in: glass)
        .accessibilityLabel("光圈 \(camera.options.aperture)")
    }

    private var apertureIndex: Binding<Double> {
        Binding(
            get: { Double(apertures.firstIndex(of: camera.options.aperture) ?? 2) },
            set: { camera.options.aperture = apertures[min(apertures.count - 1, max(0, Int($0.rounded())))] }
        )
    }

    private var apertureSlider: some View {
        HStack(spacing: 10) {
            Text(String(format: "ƒ%g", Double(camera.options.aperture)))
                .font(.footnote.weight(.bold).monospacedDigit()).foregroundStyle(gold).frame(width: 44)
            Slider(value: apertureIndex, in: 0...Double(apertures.count - 1), step: 1)
                .tint(gold)
            Button { apertureOpen = false } label: {
                Image(systemName: "checkmark").font(.footnote.bold()).frame(width: 30, height: 30)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 14).frame(height: 44)
        .glassEffect(.regular.interactive(), in: .capsule)
        .glassEffectID("aperture", in: glass)
        .padding(.horizontal, 24)
        .sensoryFeedback(.selection, trigger: camera.options.aperture)
    }

    // MARK: Modes and shutter

    private var modes: some View {
        HStack(spacing: 26) {
            ForEach(Mode.allCases) { m in
                let chosen = camera.options.mode == m
                Button { withAnimation(.snappy) { camera.options.mode = m } } label: {
                    Text(m.rawValue)
                        .font(.subheadline.weight(chosen ? .bold : .medium))
                        .foregroundStyle(chosen ? gold : .white.opacity(0.7))
                        .tracking(2)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .disabled(count > 0 || camera.busy)
        .opacity(camera.fullscreen ? 0 : 1)
    }

    private var controls: some View {
        GlassEffectContainer(spacing: 20) {
            HStack {
                Button { if camera.last != nil { review = true } else { settings = true } } label: {
                    Group {
                        if let data = camera.last, let thumb = thumbnail(data) {
                            Image(uiImage: thumb).resizable().scaledToFill()
                                .frame(width: 54, height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        } else {
                            Image(systemName: "photo.on.rectangle").font(.title3).frame(width: 54, height: 54)
                        }
                    }
                }
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
                .accessibilityLabel(camera.last == nil ? "拍摄信息" : "查看上张照片")
                Spacer()
                Button(action: shutter) {
                    ZStack {
                        Circle().fill(portrait ? gold : .white).frame(width: 64, height: 64)
                            .scaleEffect(camera.busy ? 0.86 : 1)
                        if camera.busy { ProgressView().tint(.black) }
                        else if count > 0 { RoundedRectangle(cornerRadius: 7).fill(.black).frame(width: 26, height: 26) }
                    }
                    .frame(width: 82, height: 82)
                    .animation(.snappy, value: camera.busy)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(!enabled && count == 0)
                .accessibilityLabel(count > 0 ? "取消倒计时" : (portrait ? "拍摄人像" : "拍照"))
                Spacer()
                Button { camera.flip() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath").font(.title3.weight(.semibold))
                        .frame(width: 54, height: 54)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(!enabled || count > 0)
                .accessibilityLabel("切换前后摄像头")
            }
        }
        .buttonStyle(.plain).foregroundStyle(.white)
        .padding(.horizontal, 34)
    }

    // MARK: Settings and review

    private var aiColour: Binding<Bool> {
        Binding(get: { camera.options.look == .auto }, set: { camera.options.look = $0 ? .auto : .clear })
    }

    private var preferences: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("AI 构图", isOn: $camera.options.ai)
                    Text("AI 根据人物和主体自动选择镜头与焦距，并在拍摄后精确裁切到预览中的取景框。手动缩放或点倍率后由你控制，轻点顶部的“手动”交还给 AI。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("自动校平", isOn: $camera.options.level)
                    Toggle("AI 调色", isOn: aiColour)
                    Toggle("智能优选", isOn: $camera.options.bestShot)
                    if camera.options.bestShot {
                        Text("光线合适的人像或动态场景连拍两张，三人以上拍三张，按睁眼、清晰度和曝光挑选。人像模式只拍一张。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: { Text("AI") }
                Section("取景") {
                    Toggle("构图与姿势提示", isOn: $guides)
                    Toggle("九宫格", isOn: $grid)
                    Toggle("胶片颗粒", isOn: $camera.options.grain)
                    Toggle("同时保留原片", isOn: $camera.options.original)
                }
                Section("当前画面") {
                    LabeledContent("场景", value: plan.scene)
                    LabeledContent("测光策略", value: plan.advice)
                    if let f = plan.framing { LabeledContent("AI 取景", value: f.label) }
                    LabeledContent("焦距", value: String(format: "%.1f×", Double(camera.meter.zoom)))
                    LabeledContent("感光度", value: "ISO \(camera.meter.iso)")
                    LabeledContent("快门", value: camera.meter.speed > 0 ? "1/\(camera.meter.speed) s" : "—")
                    LabeledContent("曝光补偿", value: String(format: "%+.2f EV", camera.meter.bias))
                    if portrait { LabeledContent("景深数据", value: camera.meter.depth ? "可用" : "此镜头不支持，改用智能分割") }
                }
                Section("说明") {
                    Text("左右滑动取景器切换拍照与人像。轻点对焦，双指缩放。相机控制键可拍照和滑动变焦。")
                    Text("取景框外的暗区是 AI 预计裁掉的部分。人像预览为近似效果，成片使用景深与人像蒙版重新计算。")
                    Text("识别、构图和调色都在设备上完成。站位只参考画面，请先确认周围安全。")
                    systemSettings
                }
            }.navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { settings = false } }
        }
    }

    private var systemSettings: some View {
        Button("打开系统设置") {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
    }

    private var reviewScreen: some View {
        NavigationStack {
            if let data = camera.last, let image = UIImage(data: data) {
                VStack(spacing: 14) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .padding(.horizontal)
                    Text(camera.lastSelection).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    if !camera.saved && !camera.busy {
                        Text("照片仅暂存于本次拍摄中，请先导出或保存").font(.footnote)
                        HStack {
                            systemSettings
                            Button("重试保存") { camera.retrySave() }
                        }.buttonStyle(.glass)
                    }
                    ShareLink(item: Image(uiImage: image), preview: SharePreview("映光", image: Image(uiImage: image))) {
                        Label("分享照片", systemImage: "square.and.arrow.up")
                    }.buttonStyle(.glassProminent)
                }.navigationTitle(camera.saved ? "已存入照片" : "上张照片").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { review = false } }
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
        if camera.last != nil && !camera.saved { replace = true; return }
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
            // AI crop: what will be kept. Dim the rest and outline the frame.
            let crop = ai ? plan.aiCrop : CGRect(x: 0, y: 0, width: 1, height: 1)
            if crop.width < 1 {
                let frame = rect(crop)
                var border = Path(CGRect(origin: .zero, size: size))
                border.addPath(Path(roundedRect: frame, cornerRadius: 14))
                ctx.fill(border, with: .color(.black.opacity(0.46)), style: FillStyle(eoFill: true))
                ctx.stroke(Path(roundedRect: frame, cornerRadius: 14), with: .color(.white.opacity(0.75)), lineWidth: 1)
            }
            if grid {
                var lines = Path()
                for n in [CGFloat(1) / 3, CGFloat(2) / 3] {
                    lines.move(to: CGPoint(x: crop.minX * w + crop.width * w * n, y: crop.minY * h))
                    lines.addLine(to: CGPoint(x: crop.minX * w + crop.width * w * n, y: crop.maxY * h))
                    lines.move(to: CGPoint(x: crop.minX * w, y: crop.minY * h + crop.height * h * n))
                    lines.addLine(to: CGPoint(x: crop.maxX * w, y: crop.minY * h + crop.height * h * n))
                }
                ctx.stroke(lines, with: .color(.white.opacity(0.35)), lineWidth: 0.6)
            }
            if guides, let s = plan.subject {
                let box = rect(s.box).insetBy(dx: -5, dy: -5)
                var corners = Path()
                for x in [box.minX, box.maxX] {
                    for y in [box.minY, box.maxY] {
                        corners.move(to: CGPoint(x: x + (x == box.minX ? 12 : -12), y: y))
                        corners.addLine(to: CGPoint(x: x, y: y))
                        corners.addLine(to: CGPoint(x: x, y: y + (y == box.minY ? 12 : -12)))
                    }
                }
                ctx.stroke(corners, with: .color(gold), lineWidth: 1.4)
            }
            // Level: shows the tilt that auto-straightening will remove (or that you should fix).
            if let roll, abs(roll) < 0.14 {
                let degrees = abs(roll) * 180 / .pi
                let c = CGPoint(x: w / 2, y: h / 2)
                let steady = degrees < 0.6
                let color: Color = steady ? gold : .white.opacity(0.85)
                var reference = Path()
                reference.move(to: CGPoint(x: c.x - 70, y: c.y)); reference.addLine(to: CGPoint(x: c.x - 40, y: c.y))
                reference.move(to: CGPoint(x: c.x + 40, y: c.y)); reference.addLine(to: CGPoint(x: c.x + 70, y: c.y))
                ctx.stroke(reference, with: .color(color), lineWidth: 1.5)
                if !steady {
                    let a = CGFloat(-roll), dx = 36 * cos(a), dy = 36 * sin(a)
                    var tilt = Path()
                    tilt.move(to: CGPoint(x: c.x - dx, y: c.y - dy)); tilt.addLine(to: CGPoint(x: c.x + dx, y: c.y + dy))
                    ctx.stroke(tilt, with: .color(level ? gold.opacity(0.8) : .white), lineWidth: 1.5)
                }
            }
        }
    }
}
