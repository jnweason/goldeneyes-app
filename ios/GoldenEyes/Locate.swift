// 黃金瞳 iOS：GE-Locate 合成孔徑定位（v1.5）
//
// 聲波測距只告訴我們「對方在 r 公尺外」（一個圓）。拿著手機自然晃動、走動時，ARKit 會精確知道
// 自己手機在空間中移動到哪裡；從不同位置量到的多個距離圓交會，就能算出對方的位置（合成孔徑）。
// 再加上相機偵測到的人物框（方向＋距離）做確認，對方走動時則依他手機回報的步行速度擴大不確定範圍。
//
// 以粒子濾波實作（每位對方 500 個假設位置），可以處理「兩個交點」等多重可能，直到確定為止才顯示標籤。
import Foundation
import QuartzCore
import simd

@inline(__always) private func hyp(_ a: Float, _ b: Float) -> Float { (a * a + b * b).squareRoot() }

final class PeerLocator {
    struct P { var x: Float; var z: Float; var w: Float }
    private(set) var ps: [P] = []
    private let N = 500
    private(set) var ranges = 0
    private(set) var lastRange: Float = 0
    private(set) var lastRangeT = Date.distantPast
    private var firstObs: simd_float2?
    private(set) var baseline: Float = 0          // 觀察者累積移動距離（合成孔徑長度）
    private var lastPredict = CACurrentMediaTime()
    var targetSpeed: Float = 0.15                   // 對方移動速度（m/s），由對方手機即時回報
    var boundTrack: Int?                            // 已確認對應的人／車框
    var boundT = 0.0

    private static func gauss() -> Float {
        let u1 = max(Float.leastNonzeroMagnitude, Float.random(in: 0..<1)), u2 = Float.random(in: 0..<1)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }

    /// 時間推進：依對方移動速度擴散
    func predict() {
        let now = CACurrentMediaTime(), dt = Float(min(1, now - lastPredict)); lastPredict = now
        guard !ps.isEmpty, dt > 0 else { return }
        let sd = (targetSpeed + 0.05) * dt
        for i in 0..<ps.count { ps[i].x += PeerLocator.gauss() * sd; ps[i].z += PeerLocator.gauss() * sd }
    }

    /// 聲波距離（3D 距離近似為水平距離；手機高度差通常 < 0.5 m）
    func addRange(_ r: Float, from o: simd_float3, sigma: Float = 0.15) {
        let o2 = simd_float2(o.x, o.z)
        if let f = firstObs { baseline = max(baseline, simd_distance(f, o2)) } else { firstObs = o2 }
        ranges += 1; lastRange = r; lastRangeT = Date()
        if ps.isEmpty {
            ps = (0..<N).map { _ in
                let th = Float.random(in: 0..<(2 * .pi)), rr = max(0.2, r + PeerLocator.gauss() * sigma)
                return P(x: o.x + rr * cos(th), z: o.z + rr * sin(th), w: 1 / Float(N))
            }
            return
        }
        for i in 0..<ps.count {
            let d = hyp(ps[i].x - o.x, ps[i].z - o.z)
            let z = (d - r) / sigma
            ps[i].w *= exp(-0.5 * z * z) + 0.01               // 0.01：容忍偶發的錯誤量測
        }
        normalize(); resampleIfNeeded()
    }

    /// 相機看到的人／車：方向（世界座標水平角）＋大約距離
    func addBearing(dir: simd_float3, from o: simd_float3, sigmaDeg: Float, depth: Float?, depthSigma: Float) {
        guard !ps.isEmpty else { return }
        let a0 = atan2(dir.x, dir.z), s = sigmaDeg * .pi / 180
        for i in 0..<ps.count {
            let vx = ps[i].x - o.x, vz = ps[i].z - o.z
            var da = atan2(vx, vz) - a0
            while da > .pi { da -= 2 * .pi }; while da < -.pi { da += 2 * .pi }
            var l = exp(-0.5 * (da / s) * (da / s))
            if let dp = depth { let z = (hyp(vx, vz) - dp) / depthSigma; l *= exp(-0.5 * z * z) }
            ps[i].w *= l + 0.005
        }
        normalize(); resampleIfNeeded()
    }

    /// 某個方向／距離上有多少比例的可能位置（用來判斷相機看到的框是不是他）
    func mass(dir: simd_float3, from o: simd_float3, tolDeg: Float, depth: Float?, depthTol: Float) -> Float {
        let a0 = atan2(dir.x, dir.z), tol = tolDeg * .pi / 180
        var m: Float = 0
        for p in ps {
            let vx = p.x - o.x, vz = p.z - o.z
            var da = atan2(vx, vz) - a0
            while da > .pi { da -= 2 * .pi }; while da < -.pi { da += 2 * .pi }
            if abs(da) > tol { continue }
            if let dp = depth, abs(hyp(vx, vz) - dp) > depthTol { continue }
            m += p.w
        }
        return m
    }

    private func normalize() {
        var s: Float = 0; for p in ps { s += p.w }
        if s <= 0 || !s.isFinite { for i in 0..<ps.count { ps[i].w = 1 / Float(ps.count) }; return }
        for i in 0..<ps.count { ps[i].w /= s }
    }
    private func resampleIfNeeded() {
        var s2: Float = 0; for p in ps { s2 += p.w * p.w }
        guard 1 / s2 < Float(N) / 2 else { return }
        var out: [P] = []; out.reserveCapacity(N)
        let step = 1 / Float(N); var u = Float.random(in: 0..<step), c = ps[0].w, i = 0
        for _ in 0..<N {
            while u > c && i < ps.count - 1 { i += 1; c += ps[i].w }
            out.append(P(x: ps[i].x + PeerLocator.gauss() * 0.04, z: ps[i].z + PeerLocator.gauss() * 0.04, w: step))
            u += step
        }
        ps = out
    }

    var mean: simd_float2 {
        var x: Float = 0, z: Float = 0; for p in ps { x += p.x * p.w; z += p.z * p.w }
        return simd_float2(x, z)
    }
    /// 不確定範圍（公尺，標準差）
    var spread: Float {
        let m = mean; var v: Float = 0
        for p in ps { let dx = p.x - m.x, dz = p.z - m.z; v += p.w * (dx * dx + dz * dz) }
        return v.squareRoot()
    }
    /// 是否已確定位置：至少 3 次測距、不確定範圍小於 max(0.5 m, 距離的 15%)
    var converged: Bool {
        guard ranges >= 3, !ps.isEmpty, Date().timeIntervalSince(lastRangeT) < 8 else { return false }
        return spread < max(0.5, 0.15 * lastRange)
    }
    func reset() { ps = []; ranges = 0; firstObs = nil; baseline = 0; boundTrack = nil }
}
