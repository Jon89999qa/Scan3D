import Foundation
import simd

/// One captured camera view (downscaled) with its pose, intrinsics, foreground mask and colors.
struct Keyframe {
    let inv: simd_float4x4      // camera-from-world
    let position: SIMD3<Float>
    let fx: Float, fy: Float, cx: Float, cy: Float
    let w: Int, h: Int
    let mask: [UInt8]           // 0 = background, 255 = object
    let rgba: [UInt8]

    /// Returns (u, v, depth) in image pixels (origin top-left).
    @inline(__always)
    func project(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let c = inv * SIMD4<Float>(p.x, p.y, p.z, 1)
        let d = -c.z
        if d < 0.05 { return SIMD3(-1, -1, d) }
        return SIMD3(fx * c.x / d + cx, cy - fy * c.y / d, d)
    }
}

/// Polygon mesh from multi-view silhouettes (visual hull) using ARKit camera poses.
/// Needs no depth sensor: only the camera and ARKit world tracking.
enum HullBuilder {
    static func build(frames: [Keyframe], center: SIMD3<Float>, size: Float, n N: Int = 96) -> Mesh {
        guard frames.count >= 3 else { return Mesh() }
        let total = N * N * N
        let h = size / Float(N - 1)
        let origin = center - SIMD3<Float>(repeating: size / 2)

        let seen = UnsafeMutablePointer<UInt8>.allocate(capacity: total)
        let bg = UnsafeMutablePointer<UInt8>.allocate(capacity: total)
        seen.initialize(repeating: 0, count: total)
        bg.initialize(repeating: 0, count: total)
        defer { seen.deallocate(); bg.deallocate() }

        for kf in frames {
            DispatchQueue.concurrentPerform(iterations: N) { z in
                for y in 0..<N {
                    for x in 0..<N {
                        let p = origin + SIMD3<Float>(Float(x), Float(y), Float(z)) * h
                        let q = kf.project(p)
                        if q.z < 0.05 { continue }
                        let iu = Int(q.x), iv = Int(q.y)
                        if q.x < 0 || q.y < 0 || iu >= kf.w || iv >= kf.h { continue }
                        let idx = (z * N + y) * N + x
                        seen[idx] &+= 1
                        if kf.mask[iv * kf.w + iu] == 0 { bg[idx] &+= 1 }
                    }
                }
            }
        }

        var occ = [Bool](repeating: false, count: total)
        for i in 0..<total {
            occ[i] = seen[i] >= 3 && Int(bg[i]) * 8 <= Int(seen[i])
        }
        // clear border so the surface is closed
        for z in 0..<N { for y in 0..<N { for x in 0..<N {
            if x == 0 || y == 0 || z == 0 || x == N - 1 || y == N - 1 || z == N - 1 { occ[(z * N + y) * N + x] = false }
        } } }

        keepLargestComponent(&occ, N)

        // smooth scalar field (3x3x3 box blur)
        var field = [Float](repeating: 0, count: total)
        for z in 1..<(N - 1) { for y in 1..<(N - 1) { for x in 1..<(N - 1) {
            var s: Float = 0
            for dz in -1...1 { for dy in -1...1 { for dx in -1...1 {
                if occ[((z + dz) * N + (y + dy)) * N + (x + dx)] { s += 1 }
            } } }
            field[(z * N + y) * N + x] = s / 27
        } } }

        var mesh = surfaceNets(field, N, origin, h)
        colorize(&mesh, frames)
        return mesh
    }

    static func keepLargestComponent(_ occ: inout [Bool], _ N: Int) {
        var label = [Int32](repeating: 0, count: occ.count)
        var best: Int32 = 0, bestSize = 0, next: Int32 = 1
        for start in 0..<occ.count where occ[start] && label[start] == 0 {
            var stack = [start]; label[start] = next; var count = 0
            while let i = stack.popLast() {
                count += 1
                let x = i % N, y = (i / N) % N, z = i / (N * N)
                let nb = [(x - 1, y, z), (x + 1, y, z), (x, y - 1, z), (x, y + 1, z), (x, y, z - 1), (x, y, z + 1)]
                for (a, b, c) in nb where a >= 0 && b >= 0 && c >= 0 && a < N && b < N && c < N {
                    let j = (c * N + b) * N + a
                    if occ[j] && label[j] == 0 { label[j] = next; stack.append(j) }
                }
            }
            if count > bestSize { bestSize = count; best = next }
            next += 1
        }
        for i in 0..<occ.count { occ[i] = (label[i] == best && best != 0) }
    }

    static func surfaceNets(_ f: [Float], _ N: Int, _ origin: SIMD3<Float>, _ h: Float) -> Mesh {
        var mesh = Mesh()
        var cellVertex = [Int32](repeating: -1, count: N * N * N)
        let edges: [(Int, Int)] = [(0, 1), (2, 3), (4, 5), (6, 7), (0, 2), (1, 3), (4, 6), (5, 7), (0, 4), (1, 5), (2, 6), (3, 7)]
        func offs(_ i: Int) -> SIMD3<Float> { SIMD3<Float>(Float(i & 1), Float((i >> 1) & 1), Float((i >> 2) & 1)) }

        for z in 0..<(N - 1) { for y in 0..<(N - 1) { for x in 0..<(N - 1) {
            var vals = [Float](repeating: 0, count: 8)
            var inside = 0
            for i in 0..<8 {
                let o = offs(i)
                vals[i] = f[((z + Int(o.z)) * N + (y + Int(o.y))) * N + (x + Int(o.x))]
                if vals[i] >= 0.5 { inside += 1 }
            }
            if inside == 0 || inside == 8 { continue }
            var sum = SIMD3<Float>.zero, cnt: Float = 0
            for (a, b) in edges where (vals[a] >= 0.5) != (vals[b] >= 0.5) {
                let t = (0.5 - vals[a]) / (vals[b] - vals[a])
                sum += offs(a) + (offs(b) - offs(a)) * t
                cnt += 1
            }
            let pos = origin + (SIMD3<Float>(Float(x), Float(y), Float(z)) + sum / cnt) * h
            cellVertex[(z * N + y) * N + x] = Int32(mesh.v.count)
            mesh.v.append(pos)
        } } }

        func cv(_ x: Int, _ y: Int, _ z: Int) -> Int32 { cellVertex[(z * N + y) * N + x] }
        func quad(_ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32, _ flip: Bool) {
            if a < 0 || b < 0 || c < 0 || d < 0 { return }
            let q = flip ? [UInt32(d), UInt32(c), UInt32(b), UInt32(a)] : [UInt32(a), UInt32(b), UInt32(c), UInt32(d)]
            mesh.f += [q[0], q[1], q[2], q[0], q[2], q[3]]
        }
        func at(_ x: Int, _ y: Int, _ z: Int) -> Bool { f[(z * N + y) * N + x] >= 0.5 }

        for z in 1..<(N - 1) { for y in 1..<(N - 1) { for x in 1..<(N - 1) {
            let a = at(x, y, z)
            if a != at(x + 1, y, z) {
                quad(cv(x, y - 1, z - 1), cv(x, y, z - 1), cv(x, y, z), cv(x, y - 1, z), !a)
            }
            if a != at(x, y + 1, z) {
                quad(cv(x - 1, y, z - 1), cv(x - 1, y, z), cv(x, y, z), cv(x, y, z - 1), !a)
            }
            if a != at(x, y, z + 1) {
                quad(cv(x - 1, y - 1, z), cv(x, y - 1, z), cv(x, y, z), cv(x - 1, y, z), !a)
            }
        } } }
        return mesh
    }

    static func colorize(_ mesh: inout Mesh, _ frames: [Keyframe]) {
        let normals = mesh.normals()
        var colors = [SIMD3<Float>](repeating: SIMD3<Float>(0.75, 0.75, 0.75), count: mesh.v.count)
        for i in 0..<mesh.v.count {
            var bestScore: Float = 0.05
            var chosen: SIMD3<Float>? = nil
            for kf in frames {
                let toCam = simd_normalize(kf.position - mesh.v[i])
                let score = simd_dot(normals[i], toCam)
                if score <= bestScore { continue }
                let q = kf.project(mesh.v[i])
                let iu = Int(q.x), iv = Int(q.y)
                if q.z < 0.05 || q.x < 0 || q.y < 0 || iu >= kf.w || iv >= kf.h { continue }
                let o = (iv * kf.w + iu) * 4
                bestScore = score
                chosen = SIMD3<Float>(Float(kf.rgba[o]), Float(kf.rgba[o + 1]), Float(kf.rgba[o + 2])) / 255
            }
            if let c = chosen { colors[i] = c }
        }
        mesh.c = colors
    }
}
