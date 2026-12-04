// 黃金瞳 iOS：人車偵測 ＋ GE-Track 即時追蹤（v1.4）
//
// 為什麼標籤會慢、會跳：偵測一次要 0.1 秒以上，舊版只在偵測完成時更新框，手機一轉動、對方一走動標籤就落後；
// 多人交錯時只用重疊面積配對，框的編號會互換，名稱就跳到別人身上。
//
// GE-Track 的做法：
//  ① 世界座標錨定：偵測到的框換算成 AR 世界中的 3D 點，之後每一幀用「當下」的相機重新投影
//     → 手機轉動、走動時標籤立即跟上，不必等下一次偵測（自我運動補償）
//  ② 運動預測：每個目標用 α-β 濾波估計移動速度，兩次偵測之間依速度推算位置
//  ③ 多目標配對：預測位置重疊度 ＋ 中心距離 ＋ 衣著顏色特徵（外觀直方圖），最小成本配對，交錯時不換人
//  ④ 偵測頻率自動調整：附近沒有黃金瞳用戶、畫面靜止或手機發燙時降低頻率省電
//
// 偵測引擎：MediaPipe EfficientDet-Lite0（人、汽車、機車、公車、卡車、腳踏車；優先用 GPU），失敗時用 Apple Vision（人體）
import Foundation
import Vision
import ARKit
import UIKit
import CoreImage
import simd
#if canImport(MediaPipeTasksVision)
import MediaPipeTasksVision
#endif

struct PersonTrack {
    let id: Int
    var cls: String                  // person / vehicle
    var rect: CGRect                 // 目前畫面上的框（每幀依相機與速度預測更新）
    var lastSeen: Double             // 最後一次被偵測到（CACurrentMediaTime）
    var hist: [(t: Double, y: Double)] = []   // 步態：(本機毫秒, 框中心 y ÷ 框高)
    var depth: Double = 0            // 估計距離（公尺）
    var lidar: Bool = false
    var metric: Bool = false         // 距離是實測（LiDAR 或地面交點），不是用身高推算
    var hits: Int = 0
    // GE-Track 狀態
    var pos: simd_float3 = .zero     // 框中心在 AR 世界中的位置
    var vel: simd_float3 = .zero     // 世界座標速度（m/s）
    var detT: Double = 0             // 最後一次偵測的時間
    var size: CGSize = .zero         // 框大小（points）
    var feat: [Float] = []           // 外觀特徵（顏色直方圖）
    var miss = 0
}

final class PersonDetector {
    private let queue = DispatchQueue(label: "ge.vision", qos: .userInitiated)
    private var busy = false
    /// 偵測結果交回的執行緒（v1.5.4：交給背景感知執行緒，不再佔用主執行緒）
    var resultQueue: DispatchQueue = .main
    private var lastRun = 0.0
    private var nextId = 1
    private(set) var tracks: [Int: PersonTrack] = [:]
    /// 兩次偵測的間隔（秒）：由雷達畫面依情況調整
    var interval = 0.1
    private(set) var engine = "Apple Vision（人體）"
    private(set) var error: String?
    private(set) var lastCount = (person: 0, vehicle: 0)
    private(set) var fps = 0.0
    private(set) var fyView = 0.0
    private(set) var latencyMs = 0.0
    private let ci = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    #if canImport(MediaPipeTasksVision)
    private var mp: ObjectDetector?
    #endif

    init() {
        #if canImport(MediaPipeTasksVision)
        if let path = Bundle.main.path(forResource: "efficientdet_lite0", ofType: "tflite") {
            func make(_ gpu: Bool) throws -> ObjectDetector {
                let o = ObjectDetectorOptions()
                o.baseOptions.modelAssetPath = path
                if gpu { o.baseOptions.delegate = .GPU }
                o.runningMode = .image
                o.maxResults = 15
                o.scoreThreshold = 0.35
                o.categoryAllowlist = ["person", "car", "truck", "bus", "motorcycle", "bicycle"]
                return try ObjectDetector(options: o)
            }
            // 只用 CPU：GPU 模式在部分 iPhone 上會讓 App 直接閃退（1.4.0 的問題），輸入已縮小到 384 px，CPU 速度足夠
            // v1.5.6：模型在背景載入（更新 App 後第一次載入要編譯模型，以前在主執行緒做，開 App 前幾秒按鈕會卡）
            engine = "MediaPipe 載入中（暫用 Apple Vision）"
            queue.async { [weak self] in
                let d = try? make(false)
                guard let self else { return }
                if let d { self.mp = d; self.engine = "MediaPipe（人、汽車、機車、公車、卡車、腳踏車）" }
                else { self.error = "MediaPipe 無法啟動，改用 Apple Vision" }
            }
        } else { error = "找不到偵測模型檔，改用 Apple Vision（僅人體）" }
        #endif
    }

    // MARK: 縮小並轉正影像（384 px；1.3.0 已驗證可用的 CGImage 方式）
    struct Input { let cg: CGImage; let rgba: [UInt8]; let w: Int; let h: Int }
    private func makeInput(_ buffer: CVPixelBuffer) -> Input? {
        let up = CIImage(cvPixelBuffer: buffer).oriented(.right)
        let s = 384 / max(up.extent.width, up.extent.height)
        var img = up.transformed(by: CGAffineTransform(scaleX: s, y: s))
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        guard let cg = ci.createCGImage(img, from: CGRect(x: 0, y: 0, width: floor(img.extent.width), height: floor(img.extent.height))) else { return nil }
        let w = cg.width, h = cg.height
        guard w > 8, h > 8 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = px.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h)); return true
        }
        return ok ? Input(cg: cg, rgba: px, w: w, h: h) : nil
    }

    /// 外觀特徵：框內上半身（衣著）區域的 4×4×4 顏色直方圖
    private static func feature(_ inp: Input, _ r: CGRect) -> [Float] {
        guard r.minX.isFinite, r.minY.isFinite, r.width.isFinite, r.height.isFinite, r.width > 2, r.height > 2 else { return [] }
        var h = [Float](repeating: 0, count: 64); var n: Float = 0
        let x0 = r.minX + r.width * 0.2, x1 = r.maxX - r.width * 0.2
        let y0 = r.minY + r.height * 0.15, y1 = r.minY + r.height * 0.7
        for i in 0..<12 { for j in 0..<16 {
            let fx = x0 + (x1 - x0) * CGFloat(i) / 11, fy = y0 + (y1 - y0) * CGFloat(j) / 15
            guard fx >= 0, fy >= 0, fx < CGFloat(inp.w), fy < CGFloat(inp.h) else { continue }
            let o = (Int(fy) * inp.w + Int(fx)) * 4
            let rr = Int(inp.rgba[o]) >> 6, g = Int(inp.rgba[o + 1]) >> 6, b = Int(inp.rgba[o + 2]) >> 6
            h[rr * 16 + g * 4 + b] += 1; n += 1
        } }
        return n > 0 ? h.map { $0 / n } : []
    }
    /// 兩個直方圖的差異（0＝相同，1＝完全不同）
    private static func featDist(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == 64, b.count == 64 else { return 0.5 }
        var bc: Float = 0; for i in 0..<64 { bc += (a[i] * b[i]).squareRoot() }
        return max(0, min(1, 1 - bc))
    }

    /// 每幀呼叫：需要時在背景執行偵測
    func process(frame: ARFrame, viewSize: CGSize) {
        let now = CACurrentMediaTime()
        guard !busy, now - lastRun >= interval, viewSize.width > 0 else { return }
        busy = true
        let dt = now - lastRun; lastRun = now
        if dt < 3 { fps = 0.8 * fps + 0.2 / dt }
        let buffer = frame.capturedImage
        let depthMap = frame.smoothedSceneDepth?.depthMap ?? frame.sceneDepth?.depthMap
        let display = frame.displayTransform(for: .portrait, viewportSize: viewSize)
        let cam = frame.camera
        let camT = cam.transform
        let intr = cam.intrinsics
        let imgW = Double(cam.imageResolution.width), imgH = Double(cam.imageResolution.height)
        // v1.5.5 地面高度：ARKit 偵測到的水平面（最低、在手機下方 0.5 m 以上者）＝地板。
        // 用「腳底 → 地板」的交點算出人物的實際距離（沒有 LiDAR 也有公寸級距離）
        let camY = camT.columns.3.y
        let floorPlane: Float? = frame.anchors.compactMap { $0 as? ARPlaneAnchor }
            .filter { $0.alignment == .horizontal && $0.extent.x * $0.extent.z > 0.25 && $0.transform.columns.3.y < camY - 0.5 }
            .map { $0.transform.columns.3.y }.min()
        queue.async { [weak self] in
            guard let self else { return }
            let t0 = CACurrentMediaTime()
            guard let input = self.makeInput(buffer) else { self.resultQueue.async { self.busy = false }; return }
            let W = CGFloat(input.w), H = CGFloat(input.h)
            var boxes: [(r: CGRect, cls: String)] = []     // 直立影像像素座標
            var usedMP = false
            #if canImport(MediaPipeTasksVision)
            if let det = self.mp, let mpi = try? MPImage(uiImage: UIImage(cgImage: input.cg)), let res = try? det.detect(image: mpi) {
                usedMP = true
                for d in res.detections {
                    guard let c = d.categories.first, let name = c.categoryName else { continue }
                    boxes.append((d.boundingBox, name == "person" ? "person" : "vehicle"))
                }
            }
            #endif
            if !usedMP {
                let req = VNDetectHumanRectanglesRequest()
                req.upperBodyOnly = false
                try? VNImageRequestHandler(cgImage: input.cg, orientation: .up, options: [:]).perform([req])
                for o in (req.results ?? []) where o.confidence > 0.5 {
                    let b = o.boundingBox
                    boxes.append((CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H), "person"))
                }
            }
            // 直立正規化 (px, py) → 原始橫向影像正規化 (py, 1-px)
            func toRaw(_ px: CGFloat, _ py: CGFloat) -> CGPoint { CGPoint(x: py, y: 1 - px) }
            func toView(_ raw: CGPoint) -> CGPoint { let n = raw.applying(display); return CGPoint(x: n.x * viewSize.width, y: n.y * viewSize.height) }
            var out: [Det] = []
            for (pb, cls) in boxes where pb.height > 8 && pb.minX.isFinite && pb.minY.isFinite && pb.width.isFinite {
                let b = CGRect(x: pb.minX / W, y: pb.minY / H, width: pb.width / W, height: pb.height / H)
                let a = toView(toRaw(b.minX, b.minY)), c = toView(toRaw(b.maxX, b.maxY))
                let r = CGRect(x: min(a.x, c.x), y: min(a.y, c.y), width: abs(c.x - a.x), height: abs(c.y - a.y))
                var lid: Double? = nil
                if let dm = depthMap {
                    lid = PersonDetector.sampleDepth(dm, rawCenter: toRaw(b.midX, b.minY + b.height * (cls == "person" ? 0.35 : 0.5)),
                                                     rawSize: CGSize(width: b.height * 0.25, height: b.width * 0.3))
                }
                // 框中心的視線方向（相機座標 → 世界座標）
                func worldDir(_ rc: CGPoint) -> simd_float3 {
                    let px = Float(Double(rc.x) * imgW), py = Float(Double(rc.y) * imgH)
                    let ray = simd_normalize(simd_float3((px - intr[2][0]) / intr[0][0], -(py - intr[2][1]) / intr[1][1], -1))
                    let w4 = camT * simd_float4(ray, 0)
                    return simd_normalize(simd_float3(w4.x, w4.y, w4.z))
                }
                let dir = worldDir(toRaw(b.midX, b.midY))
                // 腳底（框底部中央）視線與地板的交點 → 水平距離。框被畫面切到底部時不使用
                var floorD: Double? = nil, floorReal = false
                if b.maxY < 0.97 {
                    let fd = worldDir(toRaw(b.midX, b.maxY))
                    let floorH = floorPlane ?? (camY - 1.35)              // 沒偵測到地板：假設手機離地約 1.35 m
                    if fd.y < (floorPlane != nil ? -0.06 : -0.2), fd.y.isFinite {
                        let tt = (floorH - camY) / fd.y
                        let hx = fd.x * tt, hz = fd.z * tt
                        let hd = Double((hx * hx + hz * hz).squareRoot())
                        if hd.isFinite, hd > 0.3, hd < 40 { floorD = hd; floorReal = floorPlane != nil }
                    }
                }
                guard dir.x.isFinite, dir.y.isFinite, dir.z.isFinite, r.minX.isFinite, r.minY.isFinite else { continue }
                out.append(Det(rect: r, cls: cls, lidar: lid, dir: dir,
                               feat: PersonDetector.feature(input, pb), floor: floorD, floorReal: floorReal))
            }
            let p0 = CGPoint(x: 0, y: 0.5).applying(display), p1 = CGPoint(x: 1, y: 0.5).applying(display)
            let viewPerImg = hypot(Double(p1.x - p0.x) * Double(viewSize.width), Double(p1.y - p0.y) * Double(viewSize.height))
            let fyView = Double(intr[0][0]) / imgW * viewPerImg
            let camPos = simd_float3(camT.columns.3.x, camT.columns.3.y, camT.columns.3.z)
            let lat = (CACurrentMediaTime() - t0) * 1000
            self.resultQueue.async {
                self.fyView = fyView
                self.latencyMs = 0.8 * self.latencyMs + 0.2 * lat
                self.update(out, fy: fyView, camPos: camPos, frameCam: cam, viewSize: viewSize, captureT: now)
                self.busy = false
            }
        }
    }

    struct Det { let rect: CGRect; let cls: String; let lidar: Double?; let dir: simd_float3; let feat: [Float]; var floor: Double? = nil; var floorReal = false }

    static func sampleDepth(_ dm: CVPixelBuffer, rawCenter: CGPoint, rawSize: CGSize) -> Double? {
        CVPixelBufferLockBaseAddress(dm, .readOnly); defer { CVPixelBufferUnlockBaseAddress(dm, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(dm) == kCVPixelFormatType_DepthFloat32, let base = CVPixelBufferGetBaseAddress(dm) else { return nil }
        let w = CVPixelBufferGetWidth(dm), h = CVPixelBufferGetHeight(dm), rb = CVPixelBufferGetBytesPerRow(dm)
        var vals: [Float] = []
        for i in -2...2 { for j in -2...2 {
            let x = Int((rawCenter.x + CGFloat(i) * rawSize.width / 5) * CGFloat(w)), y = Int((rawCenter.y + CGFloat(j) * rawSize.height / 5) * CGFloat(h))
            guard x >= 0, x < w, y >= 0, y < h else { continue }
            let v = base.advanced(by: y * rb + x * 4).assumingMemoryBound(to: Float.self).pointee
            if v.isFinite, v > 0.2 { vals.append(v) }
        } }
        guard vals.count >= 5 else { return nil }
        vals.sort(); let m = Double(vals[vals.count / 2])
        return m < 4.8 ? m : nil
    }

    private func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b); if i.isNull { return 0 }
        let ia = i.width * i.height; return ia / (a.width * a.height + b.width * b.height - ia)
    }

    /// 目標在某時刻的世界位置（依速度推算，最多 0.6 秒）
    private func predicted(_ t: PersonTrack, at time: Double) -> simd_float3 { t.pos + t.vel * Float(min(0.6, max(0, time - t.detT))) }

    private func rectAt(_ t: PersonTrack, cam: ARCamera, viewSize: CGSize, time: Double) -> CGRect? {
        let p = predicted(t, at: time)
        let inv = cam.transform.inverse * simd_float4(p, 1)
        if inv.z > -0.1 { return nil }                       // 跑到相機背後
        let c = cam.projectPoint(p, orientation: .portrait, viewportSize: viewSize)
        guard c.x.isFinite, c.y.isFinite, abs(c.x) < 20000, abs(c.y) < 20000 else { return nil }
        return CGRect(x: c.x - t.size.width / 2, y: c.y - t.size.height / 2, width: t.size.width, height: t.size.height)
    }

    /// 偵測結果 → 最小成本配對 → 更新追蹤
    private func update(_ dets: [Det], fy: Double, camPos: simd_float3, frameCam: ARCamera, viewSize: CGSize, captureT: Double) {
        let tms = Date().timeIntervalSince1970 * 1000
        lastCount = (dets.filter { $0.cls == "person" }.count, dets.filter { $0.cls != "person" }.count)
        var pred: [Int: CGRect] = [:]
        for (id, t) in tracks { if let r = rectAt(t, cam: frameCam, viewSize: viewSize, time: captureT) { pred[id] = r } }
        var pairs: [(cost: Float, d: Int, id: Int)] = []
        for (i, d) in dets.enumerated() {
            for (id, t) in tracks where t.cls == d.cls {
                guard let pr = pred[id] else { continue }
                let ov = iou(pr, d.rect)
                let diag = max(40, hypot(d.rect.width, d.rect.height))
                let cd = hypot(pr.midX - d.rect.midX, pr.midY - d.rect.midY) / diag
                let sz = abs(log(max(1, d.rect.height) / max(1, pr.height)))
                if ov < 0.05 && cd > 0.9 { continue }
                let app = PersonDetector.featDist(t.feat, d.feat)
                let cost = Float(1 - ov) * 0.45 + Float(min(cd, 1.5)) * 0.3 + Float(min(sz, 1)) * 0.15 + app * 0.5
                if cost < 0.85 { pairs.append((cost, i, id)) }
            }
        }
        pairs.sort { $0.cost < $1.cost }
        var usedD = Set<Int>(), usedT = Set<Int>()
        var assign: [Int: Int] = [:]
        for p in pairs where !usedD.contains(p.d) && !usedT.contains(p.id) { assign[p.d] = p.id; usedD.insert(p.d); usedT.insert(p.id) }

        for (i, d) in dets.enumerated() {
            var pin = d.rect.height > 4 && fy > 0 ? fy * (d.cls == "person" ? 1.65 : 1.5) / Double(d.rect.height) : 3
            if !pin.isFinite || pin <= 0 { pin = 3 }
            let id: Int
            if let a = assign[i] { id = a } else { id = nextId; nextId += 1 }
            var t = tracks[id] ?? PersonTrack(id: id, cls: d.cls, rect: d.rect, lastSeen: captureT)
            // 距離來源優先順序：LiDAR ＞ 腳底與地板交點 ＞ 身高推算
            let dist0 = d.lidar ?? d.floor ?? pin
            let metric = d.lidar != nil || d.floorReal
            t.depth = t.hits == 0 || metric != t.metric ? dist0 : 0.7 * t.depth + 0.3 * dist0
            t.lidar = d.lidar != nil
            t.metric = metric
            if !t.depth.isFinite || t.depth <= 0 { t.depth = 3 }
            let meas = camPos + d.dir * Float(min(300, max(0.8, t.depth)))
            if t.hits == 0 { t.pos = meas; t.vel = .zero }
            else {
                // α-β 濾波：位置與速度
                let dt = Float(max(0.03, min(1, captureT - t.detT)))
                let pp = t.pos + t.vel * dt
                let res = meas - pp
                t.pos = pp + res * 0.65
                var v = t.vel + res * (0.25 / dt)
                v.y = 0                                         // 人車在水平面移動，垂直速度視為雜訊
                let sp = simd_length(v); if sp > 12 { v *= 12 / sp }
                t.vel = v
            }
            t.detT = captureT; t.lastSeen = captureT; t.hits += 1; t.miss = 0
            t.size = t.hits == 1 ? d.rect.size : CGSize(width: t.size.width * 0.5 + d.rect.width * 0.5, height: t.size.height * 0.5 + d.rect.height * 0.5)
            t.rect = d.rect
            if !d.feat.isEmpty { t.feat = t.feat.count == 64 ? zip(t.feat, d.feat).map { $0 * 0.8 + $1 * 0.2 } : d.feat }
            t.hist.append((tms, Double(d.rect.midY / max(d.rect.height, 1))))
            if t.hist.count > 160 { t.hist.removeFirst(t.hist.count - 160) }
            tracks[id] = t
        }
        for (id, var t) in tracks where !usedT.contains(id) && t.detT < captureT { t.miss += 1; tracks[id] = t }
        // 被短暫遮住時以預測位置繼續顯示（穩定目標 1 秒、新目標 0.4 秒）
        tracks = tracks.filter { captureT - $0.value.lastSeen < ($0.value.hits >= 3 ? 1.0 : 0.4) }
    }

    /// 每幀呼叫：用目前相機與目標速度重新計算每個框（跟隨畫面更新，不必等偵測）
    func predict(frame: ARFrame, viewSize: CGSize) {
        let now = CACurrentMediaTime()
        // v1.5.6：超過 1.2 秒沒被偵測到的框直接移除（人走出畫面、鏡頭轉開，標籤不殘留）
        tracks = tracks.filter { now - $0.value.lastSeen < 1.2 }
        for (id, var t) in tracks where t.hits > 0 {
            if let r = rectAt(t, cam: frame.camera, viewSize: viewSize, time: now) { t.rect = r; tracks[id] = t }
        }
    }

    /// 是否有目標正在移動（決定偵測頻率）
    var anyMoving: Bool { tracks.values.contains { simd_length($0.vel) > 0.4 } }

    /// 取出某段時間（本機毫秒）重新取樣為 10 Hz × 40 點
    static func resample(_ hist: [(t: Double, y: Double)], endT: Double) -> [Double]? {
        let start = endT - 3900
        guard let f = hist.first, let l = hist.last, f.t <= start + 300, l.t >= endT - 300 else { return nil }
        var out: [Double] = []; var j = 0
        for k in 0..<40 {
            let t = start + Double(k) * 100
            while j < hist.count - 2 && hist[j + 1].t < t { j += 1 }
            let a = hist[j], b = hist[min(j + 1, hist.count - 1)]
            let w = b.t > a.t ? max(0, min(1, (t - a.t) / (b.t - a.t))) : 0
            out.append(a.y + (b.y - a.y) * w)
        }
        return out
    }
}
