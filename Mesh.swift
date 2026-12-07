import Foundation
import SceneKit
import UIKit
import simd

struct Mesh {
    var v: [SIMD3<Float>] = []
    var c: [SIMD3<Float>] = []
    var f: [UInt32] = []

    func normals() -> [SIMD3<Float>] {
        var n = [SIMD3<Float>](repeating: .zero, count: v.count)
        var i = 0
        while i + 2 < f.count {
            let a = Int(f[i]), b = Int(f[i + 1]), d = Int(f[i + 2])
            let fn = simd_cross(v[b] - v[a], v[d] - v[a])
            n[a] += fn; n[b] += fn; n[d] += fn
            i += 3
        }
        return n.map { simd_length($0) > 0 ? simd_normalize($0) : SIMD3<Float>(0, 1, 0) }
    }
}

enum Exporter {
    static func obj(_ m: Mesh) -> String {
        var lines: [String] = ["# Scan3D export"]
        lines.reserveCapacity(m.v.count * 2 + m.f.count / 3 + 4)
        let n = m.normals()
        for i in 0..<m.v.count {
            let p = m.v[i], c = m.c.count > i ? m.c[i] : SIMD3<Float>(0.8, 0.8, 0.8)
            lines.append("v \(p.x) \(p.y) \(p.z) \(c.x) \(c.y) \(c.z)")
        }
        for x in n { lines.append("vn \(x.x) \(x.y) \(x.z)") }
        var i = 0
        while i + 2 < m.f.count {
            let a = m.f[i] + 1, b = m.f[i + 1] + 1, d = m.f[i + 2] + 1
            lines.append("f \(a)//\(a) \(b)//\(b) \(d)//\(d)")
            i += 3
        }
        return lines.joined(separator: "\n")
    }

    static func ply(_ m: Mesh) -> String {
        var s = "ply\nformat ascii 1.0\nelement vertex \(m.v.count)\nproperty float x\nproperty float y\nproperty float z\nproperty uchar red\nproperty uchar green\nproperty uchar blue\n"
        let faces = m.f.count / 3
        if faces > 0 { s += "element face \(faces)\nproperty list uchar int vertex_indices\n" }
        s += "end_header\n"
        var lines: [String] = []
        for i in 0..<m.v.count {
            let p = m.v[i], c = m.c.count > i ? m.c[i] : SIMD3<Float>(0.8, 0.8, 0.8)
            lines.append("\(p.x) \(p.y) \(p.z) \(Int(c.x * 255)) \(Int(c.y * 255)) \(Int(c.z * 255))")
        }
        var i = 0
        while i + 2 < m.f.count {
            lines.append("3 \(m.f[i]) \(m.f[i + 1]) \(m.f[i + 2])")
            i += 3
        }
        return s + lines.joined(separator: "\n")
    }

    @discardableResult
    static func usdz(_ m: Mesh, to url: URL) -> Bool {
        guard !m.v.isEmpty, !m.f.isEmpty else { return false }
        let verts = m.v.map { SCNVector3($0.x, $0.y, $0.z) }
        let norms = m.normals().map { SCNVector3($0.x, $0.y, $0.z) }
        var cols: [Float] = []
        for i in 0..<m.v.count {
            let c = m.c.count > i ? m.c[i] : SIMD3<Float>(0.8, 0.8, 0.8)
            cols += [c.x, c.y, c.z, 1]
        }
        let cdata = cols.withUnsafeBufferPointer { Data(buffer: $0) }
        let colorSource = SCNGeometrySource(data: cdata, semantic: .color, vectorCount: m.v.count,
                                            usesFloatComponents: true, componentsPerVector: 4,
                                            bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
        let element = SCNGeometryElement(indices: m.f, primitiveType: .triangles)
        let geo = SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(normals: norms), colorSource],
                              elements: [element])
        let mat = SCNMaterial()
        mat.diffuse.contents = UIColor.white
        mat.isDoubleSided = true
        geo.materials = [mat]
        let scene = SCNScene()
        scene.rootNode.addChildNode(SCNNode(geometry: geo))
        return scene.write(to: url, options: nil, delegate: nil, progressHandler: nil)
    }
}
