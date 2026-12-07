import ARKit
import SceneKit
import Vision
import CoreImage
import UIKit

enum ScanMode: String, CaseIterable, Identifiable {
    case pano = "360", object = "OBJECT", space = "SPACE", floorplan = "FLOORPLAN", image = "IMAGE"
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

struct WallSegment: Identifiable {
    let id = UUID()
    var a: SIMD2<Float>
    var b: SIMD2<Float>
    var bottom: Float
    var top: Float
}

final class ScanEngine: NSObject, ObservableObject, ARSessionDelegate, ARSCNViewDelegate {
    let session = ARSession()
    let scene = SCNScene()

    @Published var mode: ScanMode = .object { didSet { if oldValue != mode { modeChanged() } } }
    @Published var isRecording = false
    @Published var autoMode = true
    @Published var hint = "Tap record button once to begin"
    @Published var busyText: String? = nil
    @Published var walls: [WallSegment] = []
    @Published var shareItems: [URL] = []
    @Published var showShare = false

    private let work = DispatchQueue(label: "scan.work")
    private let ciContext = CIContext()

    // object mode
    private let boxSize: Float = 0.5
    private var center = SIMD3<Float>.zero
    private var frames: [Keyframe] = []          // work queue only
    private var keyDirs: [SIMD3<Float>] = []
    private var lastKeyTime: TimeInterval = 0
    private var busy = false
    private var manualRequested = false
    private var boxNode: SCNNode?
    // space mode
    private var points: [UInt64: SIMD3<Float>] = [:]
    // 360 mode
    private var lastYaw: Float? = nil
    private var panoShots: [Data] = []

    override init() {
        super.init()
        session.delegate = self
    }

    func startSession(reset: Bool = false) {
        let config = ARWorldTrackingConfiguration()   // no LiDAR / scene reconstruction required
        config.planeDetection = [.horizontal, .vertical]
        config.environmentTexturing = .none
        if reset {
            session.run(config, options: [.resetTracking, .removeExistingAnchors])
        } else {
            session.run(config)
        }
    }

    // MARK: Controls

    var idleHint: String { "Tap record button once to begin" }

    private func modeChanged() {
        if isRecording { cancel() }
        hint = idleHint
        walls = []
    }

    func toggleRecord() {
        if busyText != nil { return }
        if mode == .image { snapImage(); return }
        isRecording ? finish() : begin()
    }

    func cancel() {
        isRecording = false
        removeBox()
        busyText = nil
        work.async { self.frames.removeAll() }
        keyDirs = []; points = [:]; panoShots = []; lastYaw = nil
        hint = idleHint
    }

    func manualCapture() {
        if isRecording && !autoMode { manualRequested = true }
    }

    private func begin() {
        isRecording = true
        switch mode {
        case .object:
            keyDirs = []; lastKeyTime = 0; busy = false
            work.async { self.frames.removeAll() }
            pickCenter()
            showBox()
            hint = "Walk slowly around the object"
        case .space:
            points = [:]
            startSession(reset: true)
            hint = "Sweep slowly across walls, floor and objects"
        case .floorplan:
            startSession(reset: true)
            walls = []
            hint = "Walk the room edge, aim at each wall"
        case .pano:
            panoShots = []; lastYaw = nil
            hint = "Stand still and turn slowly all the way around"
        case .image:
            break
        }
    }

    private func finish() {
        isRecording = false
        removeBox()
        switch mode {
        case .object:
            busyText = "Building 3D model..."
            let c = center, s = boxSize
            work.async {
                let mesh = HullBuilder.build(frames: self.frames, center: c, size: s)
                self.frames.removeAll()
                DispatchQueue.main.async { self.finishObject(mesh) }
            }
        case .space: exportSpace()
        case .floorplan: exportFloorplan()
        case .pano: exportPano()
        case .image: break
        }
    }

    // MARK: Frame updates

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard isRecording else { return }
        switch mode {
        case .object: considerKeyframe(frame)
        case .space:
            if let fp = frame.rawFeaturePoints {
                for (i, id) in fp.identifiers.enumerated() { points[id] = fp.points[i] }
                hint = "Points: \(points.count). Tap record again to finish"
            }
        case .pano: considerPano(frame)
        default: break
        }
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { refreshWalls() }
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { refreshWalls() }

    private func refreshWalls() {
        guard mode == .floorplan else { return }
        walls = computeWalls()
    }

    // MARK: Object scanning

    private func pickCenter() {
        guard let f = session.currentFrame else { return }
        let q = f.raycastQuery(from: CGPoint(x: 0.5, y: 0.5), allowing: .estimatedPlane, alignment: .any)
        if let hit = session.raycast(q).first {
            let p = hit.worldTransform.columns.3
            center = SIMD3<Float>(p.x, p.y + boxSize * 0.4, p.z)
        } else {
            let t = f.camera.transform
            let fwd = -SIMD3<Float>(t.columns.2.x, t.columns.2.y, t.columns.2.z)
            let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            center = pos + fwd * 0.5
        }
    }

    private func showBox() {
        let box = SCNBox(width: CGFloat(boxSize), height: CGFloat(boxSize), length: CGFloat(boxSize), chamferRadius: 0)
        let m = SCNMaterial()
        m.diffuse.contents = UIColor(red: 0.96, green: 0.78, blue: 0.35, alpha: 1)
        m.fillMode = .lines
        m.lightingModel = .constant
        box.materials = [m]
        let n = SCNNode(geometry: box)
        n.simdPosition = center
        scene.rootNode.addChildNode(n)
        boxNode = n
    }

    private func removeBox() { boxNode?.removeFromParentNode(); boxNode = nil }

    private func considerKeyframe(_ frame: ARFrame) {
        guard !busy, keyDirs.count < 90 else { return }
        let t = frame.camera.transform
        let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let dist = simd_length(pos - center)
        guard dist > 0.15, dist < 2.0 else { return }
        let dir = simd_normalize(pos - center)
        if autoMode {
            if frame.timestamp - lastKeyTime < 0.25 { return }
            let cosMin = cos(Float(8) * .pi / 180)
            for d in keyDirs where simd_dot(d, dir) > cosMin { return }
        } else {
            guard manualRequested else { return }
            manualRequested = false
        }
        keyDirs.append(dir)
        lastKeyTime = frame.timestamp
        busy = true
        hint = "Views captured: \(keyDirs.count). Tap record again to finish"
        let buf = frame.capturedImage
        let k = frame.camera.intrinsics
        let c = center
        work.async { [weak self] in self?.process(buf, t, k, c) }
    }

    private func process(_ buffer: CVPixelBuffer, _ transform: simd_float4x4, _ K: simd_float3x3, _ center: SIMD3<Float>) {
        defer { DispatchQueue.main.async { self.busy = false } }
        let w0 = CGFloat(CVPixelBufferGetWidth(buffer)), h0 = CGFloat(CVPixelBufferGetHeight(buffer))
        let s = 512 / max(w0, h0)
        let W = Int(w0 * s), H = Int(h0 * s)
        let ci = CIImage(cvPixelBuffer: buffer).transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = ciContext.createCGImage(ci, from: CGRect(x: 0, y: 0, width: W, height: H)) else { return }

        var rgba = [UInt8](repeating: 0, count: W * H * 4)
        let ok: Bool = rgba.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(data: ptr.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
            return true
        }
        guard ok else { return }

        let inv = simd_inverse(transform)
        let kf0 = Keyframe(inv: inv, position: SIMD3<Float>(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z),
                           fx: K.columns.0.x * Float(s), fy: K.columns.1.y * Float(s),
                           cx: K.columns.2.x * Float(s), cy: K.columns.2.y * Float(s),
                           w: W, h: H, mask: [], rgba: rgba)
        let cpt = kf0.project(center)

        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cg, orientation: .up)
        do { try handler.perform([req]) } catch { return }
        guard let obs = req.results?.first else { return }

        var instances = obs.allInstances
        if let label = labelAt(obs.instanceMask, u: cpt.x / Float(W), v: cpt.y / Float(H)), label != 0 {
            instances = IndexSet(integer: label)
        }
        guard let maskBuf = try? obs.generateScaledMaskForImage(forInstances: instances, from: handler) else { return }
        let mask = readMask(maskBuf, W, H)

        let kf = Keyframe(inv: inv, position: kf0.position, fx: kf0.fx, fy: kf0.fy, cx: kf0.cx, cy: kf0.cy,
                          w: W, h: H, mask: mask, rgba: rgba)
        frames.append(kf)
    }

    private func labelAt(_ buf: CVPixelBuffer, u: Float, v: Float) -> Int? {
        guard u >= 0, v >= 0, u < 1, v < 1 else { return nil }
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf)
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        let x = Int(u * Float(w)), y = Int(v * Float(h))
        return Int(base.load(fromByteOffset: y * bpr + x, as: UInt8.self))
    }

    private func readMask(_ buf: CVPixelBuffer, _ W: Int, _ H: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        var out = [UInt8](repeating: 0, count: W * H)
        let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf)
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return out }
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        let isFloat = CVPixelBufferGetPixelFormatType(buf) == kCVPixelFormatType_OneComponent32Float
        for y in 0..<H {
            let sy = min(h - 1, y * h / H)
            for x in 0..<W {
                let sx = min(w - 1, x * w / W)
                if isFloat {
                    let v = base.load(fromByteOffset: sy * bpr + sx * 4, as: Float.self)
                    out[y * W + x] = v > 0.5 ? 255 : 0
                } else {
                    let v = base.load(fromByteOffset: sy * bpr + sx, as: UInt8.self)
                    out[y * W + x] = v > 0 ? 255 : 0
                }
            }
        }
        return out
    }

    private func finishObject(_ mesh: Mesh) {
        busyText = nil
        hint = idleHint
        guard !mesh.v.isEmpty else {
            hint = "Not enough data. Circle the object slowly and try again"
            return
        }
        let dir = outputDir("Object")
        var urls: [URL] = []
        let obj = dir.appendingPathComponent("object.obj")
        try? Exporter.obj(mesh).write(to: obj, atomically: true, encoding: .utf8); urls.append(obj)
        let ply = dir.appendingPathComponent("object.ply")
        try? Exporter.ply(mesh).write(to: ply, atomically: true, encoding: .utf8); urls.append(ply)
        let usdz = dir.appendingPathComponent("object.usdz")
        if Exporter.usdz(mesh, to: usdz) { urls.append(usdz) }
        present(urls)
    }

    // MARK: Space + floorplan

    private func planeMesh() -> Mesh {
        var m = Mesh()
        for case let a as ARPlaneAnchor in (session.currentFrame?.anchors ?? []) {
            let base = UInt32(m.v.count)
            for v in a.geometry.vertices {
                let w = a.transform * SIMD4<Float>(v.x, v.y, v.z, 1)
                m.v.append(SIMD3<Float>(w.x, w.y, w.z))
                m.c.append(a.alignment == .vertical ? SIMD3<Float>(0.75, 0.8, 0.9) : SIMD3<Float>(0.8, 0.7, 0.55))
            }
            for i in a.geometry.triangleIndices { m.f.append(base + UInt32(i)) }
        }
        return m
    }

    private func exportSpace() {
        let mesh = planeMesh()
        var cloud = Mesh()
        cloud.v = Array(points.values)
        cloud.c = [SIMD3<Float>](repeating: SIMD3<Float>(0.9, 0.9, 0.9), count: cloud.v.count)
        guard !mesh.v.isEmpty || !cloud.v.isEmpty else { hint = "Nothing detected yet. Try again"; return }
        let dir = outputDir("Space")
        var urls: [URL] = []
        if !mesh.v.isEmpty {
            let o = dir.appendingPathComponent("space.obj")
            try? Exporter.obj(mesh).write(to: o, atomically: true, encoding: .utf8); urls.append(o)
            let u = dir.appendingPathComponent("space.usdz")
            if Exporter.usdz(mesh, to: u) { urls.append(u) }
        }
        if !cloud.v.isEmpty {
            let p = dir.appendingPathComponent("space_points.ply")
            try? Exporter.ply(cloud).write(to: p, atomically: true, encoding: .utf8); urls.append(p)
        }
        present(urls)
    }

    private func computeWalls() -> [WallSegment] {
        var out: [WallSegment] = []
        for case let a as ARPlaneAnchor in (session.currentFrame?.anchors ?? []) where a.alignment == .vertical {
            let wv: [SIMD3<Float>] = a.geometry.vertices.map {
                let w = a.transform * SIMD4<Float>($0.x, $0.y, $0.z, 1); return SIMD3<Float>(w.x, w.y, w.z)
            }
            guard !wv.isEmpty else { continue }
            let n = a.transform.columns.1
            var t = SIMD2<Float>(-n.z, n.x)                 // horizontal tangent of the wall
            let len = simd_length(t); if len < 0.001 { continue }
            t /= len
            var smin = Float.greatestFiniteMagnitude, smax = -Float.greatestFiniteMagnitude
            var ymin = Float.greatestFiniteMagnitude, ymax = -Float.greatestFiniteMagnitude
            var mean = SIMD2<Float>.zero
            for p in wv {
                let s = p.x * t.x + p.z * t.y
                smin = min(smin, s); smax = max(smax, s)
                ymin = min(ymin, p.y); ymax = max(ymax, p.y)
                mean += SIMD2<Float>(p.x, p.z)
            }
            mean /= Float(wv.count)
            let sm = mean.x * t.x + mean.y * t.y
            out.append(WallSegment(a: mean + t * (smin - sm), b: mean + t * (smax - sm), bottom: ymin, top: ymax))
        }
        return out
    }

    private func exportFloorplan() {
        let segs = computeWalls()
        guard !segs.isEmpty else { hint = "No walls found. Aim at walls and try again"; return }
        let dir = outputDir("Floorplan")
        var urls: [URL] = []

        // SVG, 100 px per meter
        let xs = segs.flatMap { [$0.a.x, $0.b.x] }, zs = segs.flatMap { [$0.a.y, $0.b.y] }
        let minX = xs.min()! - 0.3, minZ = zs.min()! - 0.3
        let wpx = Int((xs.max()! + 0.3 - minX) * 100), hpx = Int((zs.max()! + 0.3 - minZ) * 100)
        var svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(wpx)\" height=\"\(hpx)\" viewBox=\"0 0 \(wpx) \(hpx)\">\n<rect width=\"100%\" height=\"100%\" fill=\"white\"/>\n"
        for s in segs {
            svg += "<line x1=\"\((s.a.x - minX) * 100)\" y1=\"\((s.a.y - minZ) * 100)\" x2=\"\((s.b.x - minX) * 100)\" y2=\"\((s.b.y - minZ) * 100)\" stroke=\"black\" stroke-width=\"8\" stroke-linecap=\"round\"/>\n"
        }
        svg += "</svg>"
        let svgURL = dir.appendingPathComponent("floorplan.svg")
        try? svg.write(to: svgURL, atomically: true, encoding: .utf8); urls.append(svgURL)

        // Walls as polygons
        var m = Mesh()
        for s in segs {
            let b = UInt32(m.v.count)
            m.v += [SIMD3(s.a.x, s.bottom, s.a.y), SIMD3(s.b.x, s.bottom, s.b.y), SIMD3(s.b.x, s.top, s.b.y), SIMD3(s.a.x, s.top, s.a.y)]
            m.c += [SIMD3<Float>](repeating: SIMD3<Float>(0.85, 0.85, 0.85), count: 4)
            m.f += [b, b + 1, b + 2, b, b + 2, b + 3, b, b + 2, b + 1, b, b + 3, b + 2]
        }
        let o = dir.appendingPathComponent("walls.obj")
        try? Exporter.obj(m).write(to: o, atomically: true, encoding: .utf8); urls.append(o)
        present(urls)
    }

    // MARK: 360 + image

    private func considerPano(_ frame: ARFrame) {
        let t = frame.camera.transform
        let yaw = atan2(-t.columns.2.x, -t.columns.2.z)
        if let last = lastYaw {
            var d = abs(yaw - last); if d > .pi { d = 2 * .pi - d }
            if d < 20 * .pi / 180 { return }
        }
        lastYaw = yaw
        if let jpg = jpeg(frame.capturedImage) {
            panoShots.append(jpg)
            hint = "Photos: \(panoShots.count). Tap record again to finish"
        }
    }

    private func jpeg(_ buf: CVPixelBuffer) -> Data? {
        let ci = CIImage(cvPixelBuffer: buf).oriented(.right)
        return ciContext.jpegRepresentation(of: ci, colorSpace: CGColorSpaceCreateDeviceRGB(), options: [:])
    }

    private func exportPano() {
        guard !panoShots.isEmpty else { return }
        let dir = outputDir("360")
        var urls: [URL] = []
        for (i, d) in panoShots.enumerated() {
            let u = dir.appendingPathComponent(String(format: "pano_%02d.jpg", i))
            try? d.write(to: u); urls.append(u)
        }
        panoShots = []
        present(urls)
    }

    private func snapImage() {
        guard let f = session.currentFrame, let d = jpeg(f.capturedImage) else { return }
        let u = outputDir("Image").appendingPathComponent("image.jpg")
        try? d.write(to: u)
        present([u])
    }

    // MARK: Output

    private func outputDir(_ name: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = docs.appendingPathComponent("Scan3D-\(name)-\(f.string(from: Date()))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func present(_ urls: [URL]) {
        hint = idleHint
        busyText = nil
        shareItems = urls
        showShare = !urls.isEmpty
    }

    // MARK: ARSCNViewDelegate (live plane overlay)

    func renderer(_ renderer: SCNSceneRenderer, nodeFor anchor: ARAnchor) -> SCNNode? {
        guard let plane = anchor as? ARPlaneAnchor, let device = renderer.device,
              let g = ARSCNPlaneGeometry(device: device) else { return nil }
        g.update(from: plane.geometry)
        let m = SCNMaterial()
        m.diffuse.contents = UIColor.white.withAlphaComponent(0.22)
        m.isDoubleSided = true
        g.materials = [m]
        return SCNNode(geometry: g)
    }

    func renderer(_ renderer: SCNSceneRenderer, didUpdate node: SCNNode, for anchor: ARAnchor) {
        if let g = node.geometry as? ARSCNPlaneGeometry, let p = anchor as? ARPlaneAnchor { g.update(from: p.geometry) }
    }
}
