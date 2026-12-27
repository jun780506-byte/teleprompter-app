import SwiftUI

struct ContentView: View {
    @StateObject private var cam = CameraManager()
    @State private var params = BeautyParams()
    @State private var stickers: [StickerItem] = []
    @State private var panel: Panel = .beauty
    @State private var showGrid = false
    @State private var toast: String?
    @State private var countdown = 0
    @State private var timerSec = 0

    enum Panel { case beauty, filter, sticker, adjust }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let img = cam.preview {
                Image(uiImage: img).resizable().scaledToFill().ignoresSafeArea()
            } else {
                Text(cam.authorized ? "相机启动中…" : "请在设置里允许相机权限")
                    .foregroundColor(.white)
            }
            if showGrid { GridOverlay() }
            stickerLayer
            VStack {
                topBar
                Spacer()
                if countdown > 0 {
                    Text("\(countdown)").font(.system(size: 90, weight: .bold))
                        .foregroundColor(.white).shadow(radius: 8)
                    Spacer()
                }
                panelView
                bottomBar
            }
            if let toast {
                Text(toast).padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.black.opacity(0.65)).foregroundColor(.white)
                    .cornerRadius(20).transition(.opacity)
            }
        }
        .onAppear { cam.params = params; cam.start() }
        .onChange(of: params) { cam.params = $0 }
        .statusBarHidden(true)
    }

    // MARK: 顶栏
    private var topBar: some View {
        HStack(spacing: 22) {
            iconBtn(cam.flashOn ? "bolt.fill" : "bolt.slash") { cam.flashOn.toggle() }
            iconBtn("grid") { showGrid.toggle() }
            iconBtn(cam.mirrorOn ? "arrow.left.and.right.square.fill" : "arrow.left.and.right.square") {
                cam.mirrorOn.toggle()
                showToast(cam.mirrorOn ? "镜像开" : "镜像关（文字不反）")
            }
            iconBtn(timerSec == 0 ? "timer" : "timer.circle.fill") {
                timerSec = timerSec == 0 ? 3 : (timerSec == 3 ? 10 : 0)
                showToast(timerSec == 0 ? "定时关" : "定时 \(timerSec) 秒")
            }
            Spacer()
            iconBtn("arrow.triangle.2.circlepath.camera") { cam.flip() }
        }
        .padding(.horizontal, 20).padding(.top, 14)
    }

    private func iconBtn(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 21))
                .foregroundColor(.white).shadow(radius: 4)
                .frame(width: 40, height: 40)
        }
    }

    // MARK: 贴纸层（拖动/缩放）
    private var stickerLayer: some View {
        GeometryReader { geo in
            ForEach($stickers) { $s in
                Text(s.text)
                    .font(.system(size: 64 * s.scale))
                    .position(x: s.x * geo.size.width, y: s.y * geo.size.height)
                    .gesture(DragGesture().onChanged { v in
                        s.x = min(max(v.location.x / geo.size.width, 0), 1)
                        s.y = min(max(v.location.y / geo.size.height, 0), 1)
                    })
                    .gesture(MagnificationGesture().onChanged { v in
                        s.scale = min(max(v, 0.4), 3.0)
                    })
                    .onLongPressGesture { stickers.removeAll { $0.id == s.id } }
            }
        }
    }

    // MARK: 面板
    @ViewBuilder private var panelView: some View {
        VStack(spacing: 10) {
            switch panel {
            case .beauty:
                ScrollView(showsIndicators: false) {
                VStack(spacing: 10) {
                slider("磨皮", $params.smooth)
                slider("美白", $params.whiten)
                slider("瘦脸", $params.slimFace)
                slider("大眼", $params.bigEyes)
                slider("发际线", $params.hairline)
                slider("背景虚化", $params.bgBlur)
                slider("祛痘祛斑", $params.blemish)
                slider("牙齿美白", $params.teethWhiten)
                slider("亮眼", $params.brightEyes)
                }
                }.frame(maxHeight: 230)
            case .filter:
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(FilterPreset.allCases) { f in
                            VStack(spacing: 5) {
                                Circle().fill(LinearGradient(
                                    colors: [.pink.opacity(0.7), .orange.opacity(0.7)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 46, height: 46)
                                    .overlay(Circle().stroke(params.filter == f ? Color.white : .clear, lineWidth: 2.5))
                                Text(f.rawValue).font(.caption2).foregroundColor(.white)
                            }
                            .onTapGesture { params.filter = f }
                        }
                    }.padding(.horizontal, 16)
                }
            case .sticker:
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(stickerLibrary, id: \.self) { e in
                            Text(e).font(.system(size: 36))
                                .onTapGesture { stickers.append(StickerItem(text: e)) }
                        }
                        Button("清空") { stickers.removeAll() }
                            .foregroundColor(.white).font(.caption)
                    }.padding(.horizontal, 16)
                }
                Text("拖动移动 · 双指缩放 · 长按删除").font(.caption2).foregroundColor(.white.opacity(0.7))
            case .adjust:
                slider("亮度", Binding(get: { params.brightness + 0.3 },
                                       set: { params.brightness = $0 - 0.3 }), range: 0...0.6)
                slider("饱和", Binding(get: { params.saturation - 0.5 },
                                       set: { params.saturation = $0 + 0.5 }), range: 0...1.0)
                slider("对比", Binding(get: { params.contrast - 0.7 },
                                       set: { params.contrast = $0 + 0.7 }), range: 0...0.6)
                slider("色温", Binding(get: { params.warmth * 0.5 + 0.5 },
                                       set: { params.warmth = ($0 - 0.5) * 2 }), range: 0...1)
            }
            HStack(spacing: 30) {
                tabBtn("美颜", .beauty); tabBtn("滤镜", .filter)
                tabBtn("贴纸", .sticker); tabBtn("调节", .adjust)
            }
        }
        .padding(.vertical, 12)
        .background(.black.opacity(0.35))
    }

    private func tabBtn(_ title: String, _ p: Panel) -> some View {
        Button(title) { panel = p }
            .foregroundColor(panel == p ? .pink : .white)
            .font(.system(size: 15, weight: panel == p ? .bold : .regular))
    }

    private func slider(_ title: String, _ value: Binding<Double>,
                        range: ClosedRange<Double> = 0...1) -> some View {
        HStack(spacing: 12) {
            Text(title).foregroundColor(.white).font(.caption).frame(width: 52, alignment: .leading)
            Slider(value: value, in: range).tint(.pink)
            Text("\(Int((value.wrappedValue - range.lowerBound) / (range.upperBound - range.lowerBound) * 100))")
                .foregroundColor(.white).font(.caption).frame(width: 30)
        }.padding(.horizontal, 20)
    }

    // MARK: 底栏
    private var bottomBar: some View {
        HStack {
            Button {
                cam.toggleRecord()
                showToast(cam.isRecording ? "录像中，再点停止" : "录像已存相册")
            } label: {
                Image(systemName: cam.isRecording ? "stop.circle.fill" : "video.circle")
                    .font(.system(size: 34)).foregroundColor(cam.isRecording ? .red : .white)
            }.frame(width: 70)
            Spacer()
            Button(action: shoot) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 74, height: 74)
                    Circle().fill(.white).frame(width: 62, height: 62)
                }
            }
            Spacer()
            Button {
                params = BeautyParams(); stickers.removeAll(); showToast("已重置")
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 26)).foregroundColor(.white)
            }.frame(width: 70)
        }
        .padding(.horizontal, 26).padding(.bottom, 26).padding(.top, 8)
        .background(.black.opacity(0.35))
    }

    private func shoot() {
        if timerSec > 0 {
            countdown = timerSec
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                countdown -= 1
                if countdown <= 0 { t.invalidate(); doCapture() }
            }
        } else { doCapture() }
    }

    private func doCapture() {
        cam.capturePhoto(stickers: stickers) { ok in
            showToast(ok ? "已保存到相册 ✓" : "保存失败，检查相册权限")
        }
    }

    private func showToast(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation { toast = nil }
        }
    }
}

struct GridOverlay: View {
    var body: some View {
        GeometryReader { geo in
            Path { p in
                for i in 1...2 {
                    let x = geo.size.width * CGFloat(i) / 3
                    let y = geo.size.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: geo.size.height))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: geo.size.width, y: y))
                }
            }.stroke(.white.opacity(0.45), lineWidth: 0.7)
        }.ignoresSafeArea()
    }
}
