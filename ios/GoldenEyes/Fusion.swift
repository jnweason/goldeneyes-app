// 黃金瞳 iOS：多來源融合——決定每個人／車／裝置的氣泡要放在畫面哪裡
// 優先順序：① UWB 相機輔助 3D 位置 ② UWB 距離＋方向 ③ 步態比對綁定人物框 ④ 單一候選規則 ⑤ GPS 方位
import Foundation
import ARKit
import simd
import UIKit

enum PlaceMethod: String {
    case uwbWorld = "UWB 精準", uwbDir = "UWB 測向", gait = "步態比對", single = "近距推定", gps = "GPS"
    var verified: Bool { self == .uwbWorld || self == .uwbDir || self == .gait }
}

struct Placement {
    let entity: Entity
    var point: CGPoint
    var distance: Double
    var method: PlaceMethod
}
struct NearItem { let entity: Entity; let distance: Double; let source: String }
struct EdgeItem { let entity: Entity; let distance: Double; let left: Bool }

final class FusionEngine {
    // 步態證據：[對方 user id][人物框 id] = (分數總和, 次數)
    private var evidence: [Int: [Int: (sum: Double, n: Int)]] = [:]
    private var usedMotionT: [Int: Double] = [:]
    private(set) var gaitBind: [Int: Int] = [:]        // user id → track id
    private(set) var singleBind: [Int: Int] = [:]
    var serverOffsetMs: Double = 0                     // 伺服器時間 − 本機時間

    /// 每秒呼叫一次：用最新的動作特徵與人物框歷史累積步態證據
    func evaluate(entities: [Entity], tracks: [Int: PersonTrack], ble: [UInt32: BLESighting], uwb: [Int: UWBReading], myLoc: CLLocation?) {
        // 移除已消失的框
        for (ref, m) in evidence { evidence[ref] = m.filter { tracks[$0.key] != nil } }
        gaitBind = gaitBind.filter { tracks[$0.value] != nil }
        var cands: [(Entity, Double?)] = []   // (對象, 可信距離)
        for e in entities where e.movable {
            var dist: Double? = nil
            if let r = uwb[e.ref], let d = r.distance, Date().timeIntervalSince(r.t) < 2 { dist = Double(d) }
            else if let eid = e.bleEid, let s = ble[UInt32(eid)] { dist = s.dist }
            else if let l = myLoc { let g = Geo.distance(l.coordinate.latitude, l.coordinate.longitude, e.lat, e.lon); if g < 40 { dist = nil } else { continue } }
            cands.append((e, dist))
            // 步態：對方有新的 4 秒動作資料才計算
            guard let acc = e.motion, acc.count == 40, let mt = e.motionT, usedMotionT[e.ref] != mt else { continue }
            usedMotionT[e.ref] = mt
            let endLocal = mt - serverOffsetMs
            for (tid, tr) in tracks {
                if let d = dist, tr.depth > 0, abs(tr.depth - d) > max(3, 0.8 * d) { continue }   // 距離明顯不符
                guard let y = PersonDetector.resample(tr.hist, endT: endLocal), let s = Gait.score(acc: acc, boxY: y) else { continue }
                var m = evidence[e.ref] ?? [:]; let o = m[tid] ?? (0, 0)
                m[tid] = (o.sum + s, o.n + 1); evidence[e.ref] = m
            }
        }
        // 決策：平均分數 > 0.45、領先次佳 0.15、至少 2 個時間窗（模擬驗證：錯綁率 0）
        var taken = Set<Int>()
        let ranked = evidence.compactMap { entry -> (Int, Int, Double, Double)? in
            let ref = entry.key, m = entry.value
            let avg = m.filter { $0.value.n >= 2 }.map { ($0.key, $0.value.sum / Double($0.value.n)) }.sorted { $0.1 > $1.1 }
            guard let b = avg.first else { return nil }
            return (ref, b.0, b.1, b.1 - (avg.count > 1 ? avg[1].1 : -1))
        }.sorted { $0.2 > $1.2 }
        var nb: [Int: Int] = [:]
        for (ref, tid, s, margin) in ranked where s > 0.45 && margin > 0.15 && !taken.contains(tid) { nb[ref] = tid; taken.insert(tid) }
        gaitBind = nb
        // 單一候選規則：近距離只有一位黃金瞳用戶、畫面近處也只有一個人
        singleBind = [:]
        let close = cands.filter { ($0.1 ?? 99) < 6 && nb[$0.0.ref] == nil }
        let closeTracks = tracks.values.filter { $0.depth > 0 && $0.depth < 7 && !taken.contains($0.id) }
        if close.count == 1, closeTracks.count == 1 { singleBind[close[0].0.ref] = closeTracks[0].id }
    }

    /// 每幀呼叫：算出畫面位置
    func place(entities: [Entity], frame: ARFrame, viewSize: CGSize, tracks: [Int: PersonTrack],
               uwb: [Int: UWBReading], ble: [UInt32: BLESighting], myLoc: CLLocation?, heading: Double?) -> ([Placement], [NearItem], [EdgeItem]) {
        var out: [Placement] = [], near: [NearItem] = [], edges: [EdgeItem] = []
        let cam = frame.camera, T = cam.transform
        let camPos = simd_float3(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        let inv = T.inverse
        var claimed = Set<Int>()

        func project(_ p: simd_float3, _ e: Entity, _ d: Double, _ m: PlaceMethod, snap: Bool) {
            let pc = inv * simd_float4(p, 1)
            if pc.z > -0.05 { edges.append(EdgeItem(entity: e, distance: d, left: pc.x < 0)); return }
            var pt = cam.projectPoint(p, orientation: .portrait, viewportSize: viewSize)
            if pt.x < -30 || pt.x > viewSize.width + 30 { edges.append(EdgeItem(entity: e, distance: d, left: pt.x < 0)); return }
            if snap {   // 投影點落在某個人物框上 → 氣泡貼齊頭頂
                if let tr = tracks.values.first(where: { !claimed.contains($0.id) && pt.x > $0.rect.minX - 24 && pt.x < $0.rect.maxX + 24 && pt.y > $0.rect.minY - $0.rect.height * 0.5 && pt.y < $0.rect.maxY }) {
                    claimed.insert(tr.id); pt = CGPoint(x: tr.rect.midX, y: tr.rect.minY - 6)
                }
            }
            out.append(Placement(entity: e, point: pt, distance: d, method: m))
        }
        let up = simd_float3(0, 1, 0)
        for e in entities {
            let gd: Double = myLoc.map { Geo.distance($0.coordinate.latitude, $0.coordinate.longitude, e.lat, e.lon) } ?? 999
            // ① ② UWB
            if let r = uwb[e.ref], Date().timeIntervalSince(r.t) < 1.5 {
                if let w = r.world {
                    let p = simd_float3(w.columns.3.x, w.columns.3.y, w.columns.3.z) + up * 0.45
                    project(p, e, Double(r.distance ?? Float(simd_distance(p, camPos))), .uwbWorld, snap: true); continue
                }
                if let dir = r.direction, let dist = r.distance {
                    let vCam = simd_float4(-dir.y, dir.x, dir.z, 0) * dist          // 裝置座標 → ARKit 相機座標
                    let w = T * vCam
                    project(camPos + simd_float3(w.x, w.y, w.z) + up * 0.45, e, Double(dist), .uwbDir, snap: true); continue
                }
                if let dist = r.distance { near.append(NearItem(entity: e, distance: Double(dist), source: "UWB 距離")); continue }
            }
            // ③ ④ 綁定到人物框
            if let tid = gaitBind[e.ref] ?? singleBind[e.ref], let tr = tracks[tid], !claimed.contains(tid) {
                claimed.insert(tid)
                out.append(Placement(entity: e, point: CGPoint(x: tr.rect.midX, y: tr.rect.minY - 6), distance: tr.depth > 0 ? tr.depth : gd,
                                     method: gaitBind[e.ref] != nil ? .gait : .single)); continue
            }
            // ⑤ GPS
            let ble1 = e.bleEid.flatMap { ble[UInt32($0)] }
            let sigma = hypot(myLoc?.horizontalAccuracy ?? 20, e.acc)
            if e.movable || e.kind == "sos" {
                if let b = ble1, b.dist < 12 { near.append(NearItem(entity: e, distance: b.dist, source: "藍牙")); continue }
                if gd < max(10, 0.8 * sigma) { near.append(NearItem(entity: e, distance: gd, source: "GPS")); continue }
            }
            if e.kind == "building", gd < (Double((e.raw["radius_m"] as? NSNumber)?.intValue ?? 40) + 20) { near.append(NearItem(entity: e, distance: gd, source: "你在建築內")); continue }
            guard let loc = myLoc, let hdg = heading else { continue }
            let rel = Geo.angDiff(Geo.bearing(loc.coordinate.latitude, loc.coordinate.longitude, e.lat, e.lon), hdg)
            var fwd = -simd_float3(T.columns.2.x, T.columns.2.y, T.columns.2.z); fwd.y = 0
            if simd_length(fwd) < 0.01 { continue }
            fwd = simd_normalize(fwd)
            let a = Float(-rel * .pi / 180)
            let rot = simd_float3(fwd.x * cos(a) + fwd.z * sin(a), 0, -fwd.x * sin(a) + fwd.z * cos(a))
            let dd = Float(min(gd, 80)), h: Float = e.kind == "merchant" ? 2.5 : (e.kind == "building" ? 8 : 0.8)
            project(camPos + rot * dd + up * (h * dd / max(Float(gd), 1) - 0.0), e, gd, .gps, snap: false)
        }
        return (out, near, edges)
    }
}
