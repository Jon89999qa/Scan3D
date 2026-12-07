import SwiftUI
import ARKit
import SceneKit

private let gold = Color(red: 0.96, green: 0.78, blue: 0.35)
private func mono(_ size: CGFloat) -> Font { .system(size: size, weight: .regular, design: .monospaced) }

struct ContentView: View {
    @StateObject private var engine = ScanEngine()
    private let isPad = UIDevice.current.userInterfaceIdiom == .pad

    var body: some View {
        GeometryReader { geo in
            let landscape = isPad && geo.size.width > geo.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                if landscape { landscapeLayout } else { portraitLayout }
            }
        }
        .sheet(isPresented: $engine.showShare) { ShareSheet(items: engine.shareItems) }
        .onAppear { engine.startSession() }
    }

    // iPhone and iPad portrait
    var portraitLayout: some View {
        VStack(spacing: 0) {
            HStack { Spacer(); CloseButton { engine.cancel() } }
                .padding(.horizontal, 20).frame(height: 84)
            viewport.aspectRatio(3.0 / 4.0, contentMode: .fit)
            Spacer(minLength: 12)
            VStack(spacing: isPad ? 44 : 34) {
                HStack(alignment: .center) {
                    AutoPill(engine: engine).frame(width: isPad ? 170 : 140, alignment: .leading)
                    Spacer()
                    RecordButton(recording: engine.isRecording, busy: engine.busyText != nil) { engine.toggleRecord() }
                    Spacer()
                    Color.clear.frame(width: isPad ? 170 : 140, height: 1)
                }
                HStack(spacing: isPad ? 44 : 26) {
                    ForEach(ScanMode.allCases) { m in ModeButton(mode: m, engine: engine) }
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: isPad ? 760 : .infinity)
    }

    // iPad landscape: viewport left, controls in a right column
    var landscapeLayout: some View {
        HStack(spacing: 0) {
            viewport.aspectRatio(4.0 / 3.0, contentMode: .fit).padding(.vertical, 20).padding(.leading, 20)
            VStack(spacing: 0) {
                HStack { Spacer(); CloseButton { engine.cancel() } }
                Spacer()
                VStack(alignment: .leading, spacing: 6) {
                    AutoPill(engine: engine)
                }.frame(width: 170, alignment: .leading)
                Spacer().frame(height: 40)
                RecordButton(recording: engine.isRecording, busy: engine.busyText != nil) { engine.toggleRecord() }
                Spacer().frame(height: 48)
                VStack(spacing: 26) {
                    ForEach(ScanMode.allCases) { m in ModeButton(mode: m, engine: engine) }
                }
                Spacer()
            }
            .frame(width: 230)
            .padding(20)
        }
    }

    var viewport: some View {
        ZStack(alignment: .top) {
            ARSceneView(engine: engine)
                .contentShape(Rectangle())
                .onTapGesture { engine.manualCapture() }
            VStack(spacing: 14) {
                HStack {
                    Text(engine.mode.label)
                        .font(mono(15)).foregroundColor(.black)
                        .padding(.horizontal, 22).padding(.vertical, 10)
                        .background(Capsule().fill(Color.white))
                    Spacer()
                }
                Text(engine.busyText ?? engine.hint)
                    .font(.system(size: 15)).foregroundColor(.black)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20).padding(.vertical, 11)
                    .background(RoundedRectangle(cornerRadius: 2).fill(Color.white))
                Spacer()
            }
            .padding(20)
            .allowsHitTesting(false)

            if engine.mode == .floorplan && !engine.walls.isEmpty {
                VStack { Spacer(); HStack { Spacer(); MiniMap(walls: engine.walls) } }.padding(14)
            }
        }
        .clipped()
    }
}

struct ARSceneView: UIViewRepresentable {
    let engine: ScanEngine
    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView(frame: .zero)
        v.session = engine.session
        v.scene = engine.scene
        v.delegate = engine
        v.automaticallyUpdatesLighting = true
        v.rendersContinuously = true
        return v
    }
    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

struct CloseButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 1.6).frame(width: 42, height: 42)
                Path { p in
                    p.move(to: CGPoint(x: -7, y: -7)); p.addLine(to: CGPoint(x: 7, y: 7))
                    p.move(to: CGPoint(x: 7, y: -7)); p.addLine(to: CGPoint(x: -7, y: 7))
                }
                .stroke(Color.white, lineWidth: 1.6).frame(width: 1, height: 1)
            }
        }
    }
}

struct AutoPill: View {
    @ObservedObject var engine: ScanEngine
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { engine.autoMode.toggle() } label: {
                Text(engine.autoMode ? "Auto" : "Manual")
                    .font(mono(15)).foregroundColor(.white)
                    .frame(width: 135, height: 38, alignment: .leading)
                    .padding(.leading, 18)
                    .frame(width: 135, height: 38, alignment: .leading)
                    .overlay(Capsule().stroke(Color.white, lineWidth: 1.6))
            }
            Text("Shutter").font(mono(13)).foregroundColor(Color(white: 0.45)).padding(.leading, 42)
        }
    }
}

struct RecordButton: View {
    let recording: Bool
    let busy: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 4).frame(width: 96, height: 96)
                RoundedRectangle(cornerRadius: recording ? 12 : 40)
                    .fill(Color.white)
                    .frame(width: recording ? 40 : 78, height: recording ? 40 : 78)
                    .opacity(busy ? 0.4 : 1)
            }
            .animation(.easeInOut(duration: 0.18), value: recording)
        }
    }
}

struct ModeButton: View {
    let mode: ScanMode
    @ObservedObject var engine: ScanEngine
    var body: some View {
        Button { engine.mode = mode } label: {
            Text(mode.rawValue)
                .font(mono(14.5))
                .foregroundColor(engine.mode == mode ? gold : .white)
        }
    }
}

struct MiniMap: View {
    let walls: [WallSegment]
    var body: some View {
        Canvas { ctx, size in
            let xs = walls.flatMap { [$0.a.x, $0.b.x] }, zs = walls.flatMap { [$0.a.y, $0.b.y] }
            guard let x0 = xs.min(), let x1 = xs.max(), let z0 = zs.min(), let z1 = zs.max() else { return }
            let span = max(x1 - x0, z1 - z0, 0.5)
            let k = (min(size.width, size.height) - 16) / CGFloat(span)
            func pt(_ v: SIMD2<Float>) -> CGPoint { CGPoint(x: 8 + CGFloat(v.x - x0) * k, y: 8 + CGFloat(v.y - z0) * k) }
            for w in walls {
                var p = Path(); p.move(to: pt(w.a)); p.addLine(to: pt(w.b))
                ctx.stroke(p, with: .color(.white), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
        }
        .frame(width: 140, height: 140)
        .background(Color.black.opacity(0.6))
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
