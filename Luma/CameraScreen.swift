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
    @State private var blink = false
    @State private var replace = false
    @State private var zoomBase: CGFloat?
    private var plan: Plan { camera.meter.plan }
    private var look: Look { camera.options.look == .auto ? plan.look : camera.options.look }
    private var enabled: Bool { camera.ready && !camera.busy && !settings && !review && !replace && phase == .active }

    var body: some View {
        GeometryReader { geo in
            let w = max(1, min(geo.size.width, (geo.size.height - 199) * 0.75))
            VStack(spacing: 0) {
                header.frame(height: 50)
                Spacer(minLength: 0)
                finder.frame(width: w, height: w * 4 / 3)
                    .clipShape(RoundedRectangle(cornerRadius: 23, style: .continuous))
                Spacer(minLength: 0)
                looks.frame(height: 52)
                controls.frame(height: 88)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black.ignoresSafeArea())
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

    private var header: some View {
        HStack(spacing: 10) {
            Button { camera.options.flash.toggle() } label: {
                Image(systemName: camera.options.flash && camera.meter.flash ? "bolt.badge.a.fill" : "bolt.slash.fill")
                    .foregroundStyle(camera.options.flash && camera.meter.flash ? gold : .white).frame(width: 26, height: 30)
            }.disabled(!camera.meter.flash).accessibilityLabel("自动闪光灯")
            Spacer()
            HStack(spacing: 7) {
                Image(systemName: "camera.aperture").foregroundStyle(gold)
                Text("映光").tracking(3).fontWeight(.semibold)
            }.accessibilityElement(children: .combine)
            Spacer()
            Button { timer = timer == 0 ? 3 : (timer == 3 ? 10 : 0) } label: {
                Group {
                    if timer > 0 { Text("\(timer)s").font(.subheadline.bold()).foregroundStyle(gold) }
                    else { Image(systemName: "timer") }
                }.frame(width: 26, height: 30)
            }.accessibilityLabel("定时拍照 \(timer) 秒")
            Button { settings = true } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 26, height: 30)
            }.accessibilityLabel("拍摄设置")
        }.padding(.horizontal, 16).buttonStyle(.glass).buttonBorderShape(.circle)
            .disabled(count > 0).opacity(camera.fullscreen ? 0 : 1)
    }

    private var finder: some View {
        GeometryReader { g in
            ZStack {
                Color(white: 0.095)
                Feed(finder: camera.finder)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        let point = CGPoint(x: location.x / g.size.width, y: location.y / g.size.height)
                        camera.tap(point)
                        lastTap = location
                    }
                    .simultaneousGesture(MagnifyGesture().onChanged { v in
                        if zoomBase == nil { zoomBase = camera.meter.zoom }
                        camera.zoom(min(10, max(0.5, (zoomBase ?? 1) * v.magnification)))
                    }.onEnded { _ in zoomBase = nil })
                if camera.ready {
                    Overlay(plan: plan, grid: grid, guides: guides, crop: camera.options.crop)
                        .allowsHitTesting(false)
                    if let tap = lastTap {
                        RoundedRectangle(cornerRadius: 8).stroke(gold, lineWidth: 1.5)
                            .frame(width: 62, height: 62).position(tap).allowsHitTesting(false)
                            .task(id: tap) {
                                try? await Task.sleep(for: .seconds(1))
                                if !Task.isCancelled { lastTap = nil }
                            }
                    }
                    if !camera.fullscreen {
                        VStack {
                            HStack {
                                Label(plan.scene, systemImage: "sparkles").foregroundStyle(gold)
                                if plan.moving || (plan.light?.backlit == 1 && !plan.faces.isEmpty) {
                                    Text(plan.advice).font(.caption2)
                                }
                                Spacer()
                                Text(look.rawValue).tracking(1)
                            }.font(.footnote.weight(.semibold)).shadow(radius: 3)
                            Spacer()
                            zooms
                            if guides { coaching }
                        }.padding(14)
                    }
                    if count > 0 {
                        Text("\(count)").font(.system(size: 98, weight: .thin, design: .rounded)).shadow(radius: 12)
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
                    Text(notice).font(.callout).padding().background(.ultraThinMaterial, in: Capsule())
                }
                if blink { Color.black.opacity(0.75).allowsHitTesting(false) }
            }
        }
    }

    private var coaching: some View {
        Button { pose += 1 } label: {
            HStack(spacing: 10) {
                Image(systemName: plan.scene.contains("人像") || plan.scene == "合影" ? "figure.stand" : "viewfinder")
                    .foregroundStyle(gold).font(.title2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(plan.direction).font(.subheadline.weight(.semibold))
                    Text(plan.poses[pose % plan.poses.count]).font(.caption).foregroundStyle(.white.opacity(0.84))
                }.minimumScaleFactor(0.75).lineLimit(2)
                Spacer(minLength: 0)
                Image(systemName: "arrow.triangle.2.circlepath").font(.footnote)
            }.padding(.vertical, 10).padding(.horizontal, 14)
                .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 20))
                .glassEffect(.clear.interactive(), in: .rect(cornerRadius: 20))
        }.buttonStyle(.plain).accessibilityHint("切换拍摄建议")
    }

    private func zoomButton(_ factor: CGFloat) -> some View {
        let selected = abs(factor - camera.meter.zoom) < 0.05
        let number = String(format: factor.rounded() == factor ? "%.0f" : "%.1f", Double(factor))
        let title = selected ? number + "×" : number
        let tint: Color = selected ? gold : Color.white
        let fill = Color.white.opacity(selected ? 0.16 : 0)
        return Button { camera.zoom(factor) } label: {
            Text(title).font(.footnote.bold()).foregroundStyle(tint)
                .frame(width: 40, height: 36).background(fill, in: Capsule())
        }
    }

    private var zooms: some View {
        HStack(spacing: 0) {
            ForEach(camera.meter.lenses, id: \.self) { z in
                zoomButton(z)
            }
            if !camera.meter.lenses.contains(where: { abs($0 - camera.meter.zoom) < 0.05 }) {
                Text(String(format: "%.1f×", camera.meter.zoom)).font(.footnote.bold()).foregroundStyle(gold).padding(.horizontal, 6)
            }
        }.buttonStyle(.plain).padding(3).background(.black.opacity(0.48), in: Capsule())
    }

    private var looks: some View {
        HStack(spacing: 0) {
            ForEach(Look.allCases) { style in
                let chosen = camera.options.look == style
                Button { camera.options.look = style } label: {
                    Text(style.title).font(.subheadline.weight(chosen ? .semibold : .regular))
                        .foregroundStyle(chosen ? gold : .white.opacity(0.78))
                        .frame(maxWidth: .infinity).frame(height: 36)
                        .background(gold.opacity(chosen ? 0.13 : 0), in: Capsule())
                }.accessibilityLabel(style.rawValue).accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }.buttonStyle(.plain).padding(.horizontal, 12).opacity(camera.fullscreen ? 0 : 1)
    }

    private var controls: some View {
        HStack {
            Button { if camera.last != nil { review = true } else { settings = true } } label: {
                if let data = camera.last, let thumb = thumbnail(data) {
                    Image(uiImage: thumb).resizable().scaledToFill().frame(width: 50, height: 50)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                } else {
                    Image(systemName: "info.circle").font(.title2).frame(width: 50, height: 50).glassEffect()
                }
            }.accessibilityLabel(camera.last == nil ? "拍摄信息" : "查看上张照片")
            Spacer()
            Button(action: shutter) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 3).frame(width: 76, height: 76)
                    if camera.busy { ProgressView() }
                    else if count > 0 { RoundedRectangle(cornerRadius: 7).fill(gold).frame(width: 30,height: 30) }
                    else { Circle().fill(.white).frame(width: 65, height: 65) }
                }
            }.disabled(!enabled).accessibilityLabel(count > 0 ? "取消倒计时" : "拍照")
            Spacer()
            Button { camera.flip() } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera").font(.title2)
                    .frame(width: 50, height: 50).glassEffect(.regular.interactive())
            }.disabled(!enabled || count > 0).accessibilityLabel("切换前后摄像头")
        }.padding(.horizontal, 38).buttonStyle(.plain)
    }

    private var preferences: some View {
        NavigationStack {
            Form {
                Section("取景") {
                    Toggle("智能两张优选", isOn: $camera.options.bestShot)
                    if camera.options.bestShot {
                        Text("光线合适的人像或动态场景会尝试连拍两张，只保存选中的照片。拍摄完成前请保持取景。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("构图与姿势提示", isOn: $guides)
                    Toggle("九宫格", isOn: $grid)
                    Toggle("自动微裁切", isOn: $camera.options.crop)
                    Toggle("胶片颗粒", isOn: $camera.options.grain)
                    Toggle("同时保留原片", isOn: $camera.options.original)
                }
                Section("相机自动测光") {
                    LabeledContent("当前策略", value: plan.advice)
                    if let m = plan.light {
                        LabeledContent("高光接近溢出", value: String(format: "%.1f%%", m.clipped * 100))
                        if !plan.faces.isEmpty {
                            LabeledContent("参与测光的人脸", value: "\(m.count)")
                        }
                    }
                    LabeledContent("场景", value: plan.scene)
                    LabeledContent("风格", value: look.rawValue)
                    LabeledContent("感光度", value: "ISO \(camera.meter.iso)")
                    LabeledContent("快门", value: camera.meter.speed > 0 ? "1/\(camera.meter.speed) s" : "—")
                    LabeledContent("曝光补偿", value: String(format: "%+.2f EV", camera.meter.bias))
                }
                Section("拍摄方法") {
                    Text("轻点对焦，双指缩放。轻点建议卡切换姿势。按相机控制键拍照，支持的设备还可轻按后滑动变焦。")
                    Text("金色圆环标出建议位置。边缘暗区指示预计裁切范围，按下快门后会复核主体。滤镜数字为风格名称，实际 ISO 由相机决定。")
                    Text("识别和调色都在设备上完成。站位只参考画面，请先确认周围安全。")
                    systemSettings
                }
            }.navigationTitle("拍摄设置").navigationBarTitleDisplayMode(.inline)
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
                VStack {
                    Image(uiImage: image).resizable().scaledToFit()
                    Text(camera.lastSelection).font(.footnote).foregroundStyle(.secondary)
                    if !camera.saved && !camera.busy {
                        Text("照片仅暂存于本次拍摄中，请先导出或保存").font(.footnote)
                        HStack {
                            systemSettings
                            Button("重试保存") { camera.retrySave() }
                        }.buttonStyle(.glass)
                    }
                    ShareLink(item: Image(uiImage: image), preview: SharePreview("映光", image: Image(uiImage: image))) {
                        Label("分享照片", systemImage: "square.and.arrow.up")
                    }.buttonStyle(.glassProminent).padding()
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
                count -= 1
            }
            guard phase == .active && !review && !settings && !Task.isCancelled else { return }
            camera.shoot()
            blink = true
            try? await Task.sleep(for: .milliseconds(110))
            blink = false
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
    let crop: Bool
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            func rect(_ r: CGRect) -> CGRect { r.applying(CGAffineTransform(scaleX: w, y: h)) }
            if crop && plan.crop.width < 1 {
                var border = Path(CGRect(origin: .zero, size: size))
                border.addRect(rect(plan.crop))
                ctx.fill(border, with: .color(.black.opacity(0.42)), style: FillStyle(eoFill: true))
            }
            if grid {
                var lines = Path()
                for n in [CGFloat(1)/3, CGFloat(2)/3] {
                    lines.move(to: CGPoint(x: w*n, y: 0)); lines.addLine(to: CGPoint(x: w*n, y: h))
                    lines.move(to: CGPoint(x: 0, y: h*n)); lines.addLine(to: CGPoint(x: w, y: h*n))
                }
                ctx.stroke(lines, with: .color(.white.opacity(0.38)), lineWidth: 0.6)
            }
            if guides, let s = plan.subject, let target = plan.target {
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
                if hypot(s.anchor.x - target.x, s.anchor.y - target.y) > 0.075 {
                    let dot = CGRect(x: target.x*w - 9, y: target.y*h - 9, width: 18, height: 18)
                    ctx.stroke(Path(ellipseIn: dot), with: .color(gold), lineWidth: 1.5)
                }
            }
        }
    }
}
