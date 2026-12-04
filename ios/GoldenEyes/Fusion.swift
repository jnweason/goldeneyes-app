// 黃金瞳 iOS：GE-Lock 多來源融合定位——決定每個人／車／店家的標籤放在畫面哪裡
// 優先順序：
//  ① UWB 相機輔助 3D 位置（iPhone↔iPhone，公分級）
//  ② UWB 距離＋方向
//  ③ UWB 距離＋影像：畫面中「距離吻合」的唯一人物框（LiDAR／針孔測距）
//  ④ 步態比對：對方手機走路晃動 ↔ 人物框上下起伏
//  ⑤ 影像鎖定：GPS 方位誤差錐內、距離吻合的唯一人／車框（中遠距 10 m ～ 1 km）
//  ⑥ 近距推定：近處只有一位用戶、畫面也只有一個人
//  ⑦ GPS 方位投影（平滑後）
// 原則：無法確定方向時放到「附近」列，絕不貼錯人。
import Foundation
import ARKit
import simd
import UIKit

enum PlaceMethod: String {
    case uwbWorld = "UWB 精準", uwbDir = "UWB 測向", uwbVision = "UWB＋影像", sonar = "聲波定位", gait = "步態比對", vision = "影像鎖定", single = "近距推定", gps = "GPS"
    var verified: Bool { self == .uwbWorld || self == .uwbDir || self == .uwbVision || self == .sonar || self == .gait }
}

/// 聲波合成孔徑定位的結果（每幀由雷達畫面提供）
struct SonarView {
    let converged: Bool
    let mean: simd_float2          // AR 世界水平位置 (x, z)
    let range: Float
    let spread: Float
    let bound: Int?                // 已確認對應的人／車框
}

struct Placement {
    let entity: Entity
    var point: CGPoint
    var distance: Double
    var method: PlaceMethod
    var onBox: Bool
}
struct NearItem { let entity: Entity; let distance: Double; let source: String }
struct EdgeItem { let entity: Entity; let distance: Double; let left: Bool }

final class FusionEngine {
    private var evidence: [Int: [Int: (sum: Double, n: Int)]] = [:]
    private var usedMotionT: [Int: Double] = [:]
    private(set) var gaitBind: [Int: Int] = [:]        // user id → track id
    private(set) var singleBind: [Int: Int] = [:]
    private var lockBind: [String: (tid: Int, t: Double)] = [:]
    private var nearBind: [String: (tid: Int, t: Double)] = [:]     // 近距推定（藍牙／聲波距離＋畫面唯一人物）   // entity id → 影像鎖定的框（黏著）
    private var smooth: [String: (lat: Double, lon: Double, t: Double)] = [:]
    private(set) var lastMethod: [String: PlaceMethod] = [:]
    var serverOffsetMs: Double = 0

    /// 對方位置平滑（降低 GPS 跳動；移動中跟得上）
    func smoothed(_ e: Entity) -> (Double, Double) {
        let now = CACurrentMediaTime()
        // 移動推算：用對方回報的速度與方向，推算兩次更新之間的位置（最多 4 秒）
        var lat = e.lat, lon = e.lon
        if e.speed > 0.6, let h = e.heading {
            let dt = min(4, e.age + Date().timeIntervalSince(e.recvAt))
            let m = e.speed * dt
            lat += m * cos(h * .pi / 180) / 111_320
            lon += m * sin(h * .pi / 180) / (111_320 * max(0.2, cos(lat * .pi / 180)))
        }
        guard let s = smooth[e.id], now - s.t < 10 else { smooth[e.id] = (lat, lon, now); return (lat, lon) }
        let d = Geo.distance(s.lat, s.lon, lat, lon)
        let a = d > 25 ? 1.0 : (e.speed > 0.6 ? 0.5 : 0.25)    // 大跳動直接採用；移動中跟得更緊
        let n = (s.lat + (lat - s.lat) * a, s.lon + (lon - s.lon) * a)
        smooth[e.id] = (n.0, n.1, now); return n
    }

    private func clsOf(_ e: Entity) -> String { e.kind == "vehicle" ? "vehicle" : "person" }

    /// 每秒呼叫一次：累積步態證據
    func evaluate(entities: [Entity], tracks: [Int: PersonTrack], ble: [UInt32: BLESighting], uwb: [Int: UWBReading], myLoc: CLLocation?) {
        for (ref, m) in evidence { evidence[ref] = m.filter { tracks[$0.key] != nil } }
        gaitBind = gaitBind.filter { tracks[$0.value] != nil }
        var cands: [(Entity, Double?)] = []
        for e in entities where e.movable {
            var dist: Double? = nil
            if let r = uwb[e.ref], let d = r.distance, Date().timeIntervalSince(r.t) < 2 { dist = Double(d) }
            else if let eid = e.bleEid, let s = ble[UInt32(truncatingIfNeeded: eid)] { dist = s.dist }
            else if let l = myLoc { let g = Geo.distance(l.coordinate.latitude, l.coordinate.longitude, e.lat, e.lon); if g >= 40 { continue } }
            cands.append((e, dist))
            guard let acc = e.motion, acc.count == 40, let mt = e.motionT, usedMotionT[e.ref] != mt else { continue }
            usedMotionT[e.ref] = mt
            let endLocal = mt - serverOffsetMs
            for (tid, tr) in tracks where tr.cls == clsOf(e) {
                if let d = dist, tr.depth > 0, abs(tr.depth - d) > max(3, 0.8 * d) { continue }
                guard let y = PersonDetector.resample(tr.hist, endT: endLocal), let s = Gait.score(acc: acc, boxY: y) else { continue }
                var m = evidence[e.ref] ?? [:]; let o = m[tid] ?? (0, 0)
                m[tid] = (o.sum + s, o.n + 1); evidence[e.ref] = m
            }
        }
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
        singleBind = [:]
        let close = cands.filter { ($0.1 ?? 99) < 7 && nb[$0.0.ref] == nil }
        let closeTracks = tracks.values.filter { $0.cls == "person" && $0.depth > 0 && $0.depth < 8 && !taken.contains($0.id) }
        if close.count == 1, closeTracks.count == 1 { singleBind[close[0].0.ref] = closeTracks[0].id }
    }

    /// 每幀呼叫：算出畫面位置
    func place(entities: [Entity], frame: ARFrame, viewSize: CGSize, fy: Double, tracks: [Int: PersonTrack],
               uwb: [Int: UWBReading], ble: [UInt32: BLESighting], myLoc: CLLocation?, heading: Double?,
               sonar: [Int: SonarView] = [:]) -> ([Placement], [NearItem], [EdgeItem]) {
        // v1.5.6：標籤只貼在「剛剛（0.8 秒內）真的被偵測到、而且還在畫面內」的人／車框上
        let tracks = tracks.filter { CACurrentMediaTime() - $0.value.lastSeen < 0.8 && $0.value.rect.intersects(CGRect(origin: .zero, size: viewSize).insetBy(dx: -20, dy: -20)) }
        var out: [Placement] = [], near: [NearItem] = [], edges: [EdgeItem] = []
        let cam = frame.camera, T = cam.transform
        let camPos = simd_float3(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        let inv = T.inverse
        var claimed = Set<Int>()
        let now = CACurrentMediaTime()
        let f = fy > 0 ? fy : Double(viewSize.height) / 1.4

        func head(_ tr: PersonTrack) -> CGPoint { CGPoint(x: tr.rect.midX, y: tr.rect.minY - 4) }
        func put(_ e: Entity, _ p: CGPoint, _ d: Double, _ m: PlaceMethod, _ box: Bool) {
            out.append(Placement(entity: e, point: p, distance: d, method: m, onBox: box)); lastMethod[e.id] = m
        }
        /// 世界座標點 → 螢幕；回傳 nil 表示在背後或畫面外（已加入邊緣提示）
        func screen(_ p: simd_float3, _ e: Entity, _ d: Double) -> CGPoint? {
            let pc = inv * simd_float4(p, 1)
            if pc.z > -0.05 { edges.append(EdgeItem(entity: e, distance: d, left: pc.x < 0)); return nil }
            let pt = cam.projectPoint(p, orientation: .portrait, viewportSize: viewSize)
            if pt.x < -30 || pt.x > viewSize.width + 30 { edges.append(EdgeItem(entity: e, distance: d, left: pt.x < 0)); return nil }
            return pt
        }
        /// 在某螢幕點附近找「距離吻合」的人/車框
        func findBox(near pt: CGPoint?, cls: String, dist: Double?, gateX: CGFloat, requireUnique: Bool) -> PersonTrack? {
            var c = tracks.values.filter { !claimed.contains($0.id) && $0.cls == cls && $0.hits >= 2 }
            if let pt { c = c.filter { abs($0.rect.midX - pt.x) < gateX + $0.rect.width / 2 } }
            if let d = dist { c = c.filter { $0.depth <= 0 || abs($0.depth - d) < ($0.metric ? max(0.6, 0.25 * d) : max(2.5, 0.6 * d)) } }
            if c.isEmpty { return nil }
            if c.count == 1 { return c[0] }
            if requireUnique { return nil }
            guard let pt else { return nil }
            let s = c.sorted { abs($0.rect.midX - pt.x) < abs($1.rect.midX - pt.x) }
            // 最接近者需明顯領先（距離差 > 2 倍）才採用
            return abs(s[0].rect.midX - pt.x) * 2 < abs(s[1].rect.midX - pt.x) ? s[0] : nil
        }
        let up = simd_float3(0, 1, 0)
        /// 框的距離是否與量到的距離吻合。
        /// 手機距離是 3D 直線距離、框距離是水平距離（兩支手機高度差約 0.6 m），兩種都比對；
        /// 框距離是實測（LiDAR／地板交點）時容許誤差小，身高推算時容許誤差大
        func rangeOK(_ t: PersonTrack, _ r: Double, precise: Bool) -> Bool {
            guard t.depth > 0 else { return !precise }
            let horiz = r > 0.65 ? (r * r - 0.36).squareRoot() : r
            let tol = (t.metric ? 0.45 + 0.15 * r : 0.8 + 0.35 * r) + (precise ? 0 : 0.6 + 0.4 * r)   // 藍牙距離本身誤差大
            return abs(t.depth - horiz) < tol || abs(t.depth - r) < tol
        }
        /// v1.5.5 近距推定（UWB、聲波方向尚未確定時的備援）——寧可不貼，也不能貼錯人：
        /// 1. 畫面中「距離吻合」的同類框只有一個
        /// 2. 附近其他黃金瞳用戶都能確定「不是這個框」：
        ///    有精準距離（聲波／UWB）且與框不吻合、或手機就在我身上；
        ///    只有藍牙／GPS、不知道精準距離的人 → 無法排除 → 不推定
        func nearGuess(_ e: Entity, _ d: Double, _ cls: String, precise: Bool) -> PersonTrack? {
            guard d < 8 else { return nil }
            var t: PersonTrack? = nil
            if let b = nearBind[e.id], now - b.t < 2, let t0 = tracks[b.tid], !claimed.contains(t0.id), t0.cls == cls, rangeOK(t0, d, precise: precise) { t = t0 }
            if t == nil {
                let c = tracks.values.filter { !claimed.contains($0.id) && $0.cls == cls && $0.hits >= 2 && rangeOK($0, d, precise: precise) }
                guard c.count == 1 else { return nil }
                t = c.first
            }
            guard let box = t else { return nil }
            for o in entities where o.ref != e.ref && o.movable {
                if out.contains(where: { $0.entity.ref == o.ref && $0.method.verified }) { continue }
                let ou: Double? = uwb[o.ref].flatMap { Date().timeIntervalSince($0.t) < 3 ? $0.distance.map(Double.init) : nil }
                if let pr = ou ?? sonar[o.ref].map({ Double($0.range) }) {
                    if pr < 0.8 { continue }                                   // 對方手機就在我身上（例如自己另一支手機）
                    if !rangeOK(box, pr, precise: true) { continue }           // 距離證明對方不是這個框
                    return nil                                                 // 對方也可能是這個框 → 分不出來
                }
                let ob = o.bleEid.flatMap { ble[UInt32(truncatingIfNeeded: $0)] }?.dist
                let og = myLoc.map { Geo.distance($0.coordinate.latitude, $0.coordinate.longitude, o.lat, o.lon) }
                if ob != nil || (og ?? 999) < 25 {
                    // 對方只有藍牙距離：我有精準距離且藍牙距離明顯與框不符時才排除，否則無法分辨
                    if precise, let ob, !rangeOK(box, ob, precise: false) { continue }
                    return nil
                }
            }
            return box
        }
        // 處理順序：越可靠的越先（先搶到框）
        let ordered = entities.sorted { a, b in
            let ra = uwb[a.ref].map { Date().timeIntervalSince($0.t) < 1.5 } ?? false
            let rb = uwb[b.ref].map { Date().timeIntervalSince($0.t) < 1.5 } ?? false
            if ra != rb { return ra }
            return (gaitBind[a.ref] != nil) && (gaitBind[b.ref] == nil)
        }
        for e in ordered {
            let (lat, lon) = e.movable ? smoothed(e) : (e.lat, e.lon)
            let gd: Double = myLoc.map { Geo.distance($0.coordinate.latitude, $0.coordinate.longitude, lat, lon) } ?? 999
            let cls = clsOf(e)
            // ①②③ UWB
            if let r = uwb[e.ref], Date().timeIntervalSince(r.t) < 1.5, let dist0 = r.distance {
                let dist = Double(dist0)
                var pt: CGPoint? = nil, m = PlaceMethod.uwbDir
                if let w = r.world {
                    let p = simd_float3(w.columns.3.x, w.columns.3.y, w.columns.3.z) + up * 0.35
                    pt = screen(p, e, dist); m = .uwbWorld
                    if pt == nil { continue }
                } else if let dir = r.direction {
                    let vCam = simd_float4(-dir.y, dir.x, dir.z, 0) * dist0          // 裝置座標 → ARKit 相機座標
                    let w = T * vCam
                    pt = screen(camPos + simd_float3(w.x, w.y, w.z) + up * 0.35, e, dist)
                    if pt == nil { continue }
                }
                if var p = pt {
                    if let tr = findBox(near: p, cls: cls, dist: dist, gateX: 60, requireUnique: false) { claimed.insert(tr.id); p = head(tr); put(e, p, dist, m, true) }
                    else { put(e, p, dist, m, false) }
                    continue
                }
                // 只有距離：畫面中距離吻合的唯一人物框
                if let tr = findBox(near: nil, cls: cls, dist: dist, gateX: 0, requireUnique: true) { claimed.insert(tr.id); put(e, head(tr), dist, .uwbVision, true); continue }
                near.append(NearItem(entity: e, distance: dist, source: "UWB \(String(format: "%.1f", dist))m（左右移動手機以取得方向）")); continue
            }
            // ③½ GE-Sonar 聲波合成孔徑定位（iPhone↔Android、手機在口袋或包包裡也可）
            if let sv = sonar[e.ref] {
                if let tid = sv.bound, let tr = tracks[tid], !claimed.contains(tid) {
                    claimed.insert(tid); put(e, head(tr), Double(sv.range), .sonar, true); continue
                }
                if sv.converged {
                    let p = simd_float3(sv.mean.x, camPos.y + 0.25, sv.mean.y)
                    guard var pt = screen(p, e, Double(sv.range)) else { continue }
                    let ang = max(0.06, Double(atan2(sv.spread, max(sv.range, 0.5))) * 1.5)
                    var onBox = false
                    if let tr = findBox(near: pt, cls: cls, dist: Double(sv.range), gateX: CGFloat(f * tan(ang)), requireUnique: true) {
                        claimed.insert(tr.id); pt = head(tr); onBox = true
                    }
                    put(e, pt, Double(sv.range), .sonar, onBox); continue
                }
                // 有聲波距離但方向尚未確定：畫面中唯一且距離吻合的人 → 近距推定；否則不顯示，提示使用者移動手機
                if let t = nearGuess(e, Double(sv.range), cls, precise: true) { claimed.insert(t.id); nearBind[e.id] = (t.id, now); put(e, head(t), Double(sv.range), .single, true); continue }
                near.append(NearItem(entity: e, distance: Double(sv.range), source: "聲波 \(String(format: "%.1f", sv.range))m 定位中")); continue
            }
            // ④ 步態比對（對方正在走路）
            if let tid = gaitBind[e.ref], let tr = tracks[tid], !claimed.contains(tid) {
                claimed.insert(tid)
                put(e, head(tr), tr.depth > 0 ? tr.depth : gd, .gait, true); continue
            }
            let ble1 = e.bleEid.flatMap { ble[UInt32(truncatingIfNeeded: $0)] }
            if e.movable, let b = ble1, let t = nearGuess(e, b.dist, cls, precise: false) {
                claimed.insert(t.id); nearBind[e.id] = (t.id, now); put(e, head(t), t.depth > 0 ? t.depth : b.dist, .single, true); continue
            }
            let sigma = max(5, hypot(myLoc?.horizontalAccuracy ?? 20, e.acc))
            if e.kind == "building", gd < (Double((e.raw["radius_m"] as? NSNumber)?.intValue ?? 40) + 20) { near.append(NearItem(entity: e, distance: gd, source: "你在建築內")); continue }
            if e.kind == "merchant", gd < max(8, 0.6 * sigma) { near.append(NearItem(entity: e, distance: gd, source: "就在這裡")); continue }
            guard let loc = myLoc, let hdg = heading else { continue }
            // ⑦ GPS 方位投影
            let rel = Geo.angDiff(Geo.bearing(loc.coordinate.latitude, loc.coordinate.longitude, lat, lon), hdg)
            var fwd = -simd_float3(T.columns.2.x, T.columns.2.y, T.columns.2.z); fwd.y = 0
            if simd_length(fwd) < 0.01 { continue }
            fwd = simd_normalize(fwd)
            let a = Float(-rel * .pi / 180)
            let rot = simd_float3(fwd.x * cos(a) + fwd.z * sin(a), 0, -fwd.x * sin(a) + fwd.z * cos(a))
            let dd = Float(min(gd, 80)), h: Float = e.kind == "merchant" ? 2.5 : (e.kind == "building" ? 8 : (e.movable ? 0.3 : 0.8))
            // v1.5：人／車／裝置只有在 GPS「方向誤差夠小」時才用 GPS 顯示。
            // 藍牙偵測得到 → 一定就在附近（GPS 室內可能偏差上百公尺，例如顯示 130 m 但人就在旁邊）→ 不用 GPS 方向
            let coneDeg = atan2(sigma, max(gd, 1)) * 180 / .pi
            if e.movable && (ble1 != nil || gd < 15 || coneDeg > 20) {
                near.append(NearItem(entity: e, distance: ble1?.dist ?? gd, source: ble1 != nil ? "藍牙（方向未知）" : "GPS 誤差大")); continue
            }
            guard let gp = screen(camPos + rot * dd + up * (h * dd / max(Float(gd), 1)), e, gd) else { continue }
            // ⑤ 影像鎖定：GPS 誤差錐（≤ 20°）內、距離吻合的唯一人／車框
            if e.movable {
                let gate = CGFloat(f * tan((coneDeg + 3) * .pi / 180))
                var tr: PersonTrack? = nil
                if let lb = lockBind[e.id], now - lb.t < 3, let t0 = tracks[lb.tid], !claimed.contains(t0.id),
                   abs(t0.rect.midX - gp.x) < gate * 1.5 + t0.rect.width / 2 { tr = t0 }       // 黏著：維持上一次的框
                if tr == nil { tr = findBox(near: gp, cls: cls, dist: gd, gateX: gate, requireUnique: true) }
                if let t = tr {
                    claimed.insert(t.id); lockBind[e.id] = (t.id, now)
                    put(e, head(t), t.depth > 0 ? t.depth : gd, .vision, true); continue
                }
                if coneDeg > 10 { near.append(NearItem(entity: e, distance: gd, source: "GPS 誤差大")); continue }
            }
            put(e, gp, gd, .gps, false)
        }
        return (out, near, edges)
    }
}
