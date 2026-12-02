// 黃金瞳 iOS：裝置端人車偵測（影像不離開手機）＋ 追蹤 ＋ LiDAR 測距 ＋ 步態歷史
// 引擎：① MediaPipe EfficientDet-Lite0（人、汽車、機車、公車、卡車、腳踏車）② Apple Vision 人體偵測（備援）
import Foundation
import Vision
import ARKit
import UIKit
import CoreImage
#if canImport(MediaPipeTasksVision)
import MediaPipeTasksVision
#endif

struct PersonTrack {
    let id: Int
    var cls: String                  // person / vehicle
    var rect: CGRect                 // 螢幕座標（points）
    var lastSeen: Double             // 秒（CACurrentMediaTime）
    var hist: [(t: Double, y: Double)] = []   // (本機時間毫秒, 框中心 y ÷ 框高)
    var depth: Double = 0            // 估計距離（公尺）：有 LiDAR 用 LiDAR，否則針孔模型
    var lidar: Bool = false
    var hits: Int = 0
}

final class PersonDetector {
    private let queue = DispatchQueue(label: "ge.vision", qos: .userInitiated)
    private var busy = false
    private var lastRun = 0.0
    private var nextId = 1
    private(set) var tracks: [Int: PersonTrack] = [:]
    var interval = 0.1
    private(set) var engine = "Apple Vision（人體）"
    private(set) var error: String?
    private(set) var lastCount = (person: 0, vehicle: 0)
    private(set) var fps = 0.0
    private(set) var fyView = 0.0
    private let ci = CIContext(options: [.useSoftwareRenderer: false])
    #if canImport(MediaPipeTasksVision)
    private var mp: ObjectDetector?
    #endif

    init() {
        #if canImport(MediaPipeTasksVision)
        if let path = Bundle.main.path(forResource: "efficientdet_lite0", ofType: "tflite") {
            do {
                let o = ObjectDetectorOptions()
                o.baseOptions.modelAssetPath = path
                o.runningMode = .image
                o.maxResults = 15
                o.scoreThreshold = 0.32
                o.categoryAllowlist = ["person", "car", "truck", "bus", "motorcycle", "bicycle"]
                mp = try ObjectDetector(options: o)
                engine = "MediaPipe（人、汽車、機車、公車、卡車、腳踏車）"
            } catch { self.error = "MediaPipe 無法啟動：\(error.localizedDescription)，改用 Apple Vision" }
        } else { self.error = "找不到偵測模型檔，改用 Apple Vision（僅人體）" }
        #endif
    }

    /// 每幀呼叫；內部自動節流，在背景執行
    func process(frame: ARFrame, viewSize: CGSize) {
        let now = CACurrentMediaTime()
        guard !busy, now - lastRun >= interval, viewSize.width > 0 else { return }
        busy = true
        let dt = now - lastRun; lastRun = now
        if dt < 2 { fps = 0.8 * fps + 0.2 / dt }
        let buffer = frame.capturedImage
        let depthMap = frame.smoothedSceneDepth?.depthMap ?? frame.sceneDepth?.depthMap
        let display = frame.displayTransform(for: .portrait, viewportSize: viewSize)
        let intr = frame.camera.intrinsics
        let imgW = Double(frame.camera.imageResolution.width)
        queue.async { [weak self] in
            guard let self else { return }
            // 直立影像正規化座標（原點左上）的框
            var boxes: [(r: CGRect, cls: String)] = []
            var usedMP = false
            #if canImport(MediaPipeTasksVision)
            if let det = self.mp {
                let up = CIImage(cvPixelBuffer: buffer).oriented(.right)
                let s = 640 / max(up.extent.width, up.extent.height)
                let img = up.transformed(by: CGAffineTransform(scaleX: s, y: s))
                if let cg = self.ci.createCGImage(img, from: img.extent) {
                    let W = CGFloat(cg.width), H = CGFloat(cg.height)
                    if let mpi = try? MPImage(uiImage: UIImage(cgImage: cg)), let res = try? det.detect(image: mpi) {
                        usedMP = true
                        for d in res.detections {
                            guard let c = d.categories.first, let name = c.categoryName else { continue }
                            let b = d.boundingBox
                            boxes.append((CGRect(x: b.minX / W, y: b.minY / H, width: b.width / W, height: b.height / H), name == "person" ? "person" : "vehicle"))
                        }
                    }
                }
            }
            #endif
            if !usedMP {
                let req = VNDetectHumanRectanglesRequest()
                req.upperBodyOnly = false
                let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .right, options: [:])
                try? handler.perform([req])
                for o in (req.results ?? []) where o.confidence > 0.5 {
                    let b = o.boundingBox   // 原點左下
                    boxes.append((CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height), "person"))
                }
            }
            // 直立正規化 (px, py) → 原始橫向影像正規化 (py, 1-px) → 螢幕
            func toRaw(_ px: CGFloat, _ py: CGFloat) -> CGPoint { CGPoint(x: py, y: 1 - px) }
            func toView(_ raw: CGPoint) -> CGPoint { let n = raw.applying(display); return CGPoint(x: n.x * viewSize.width, y: n.y * viewSize.height) }
            var out: [(CGRect, String, Double?)] = []
            for (b, cls) in boxes {
                let a = toView(toRaw(b.minX, b.minY)), c = toView(toRaw(b.maxX, b.maxY))
                let r = CGRect(x: min(a.x, c.x), y: min(a.y, c.y), width: abs(c.x - a.x), height: abs(c.y - a.y))
                // LiDAR：取框中央區域的深度中位數
                var lid: Double? = nil
                if let dm = depthMap {
                    lid = PersonDetector.sampleDepth(dm, rawCenter: toRaw(b.midX, b.minY + b.height * (cls == "person" ? 0.35 : 0.5)),
                                                     rawSize: CGSize(width: b.height * 0.25, height: b.width * 0.3))
                }
                out.append((r, cls, lid))
            }
            let p0 = CGPoint(x: 0, y: 0.5).applying(display), p1 = CGPoint(x: 1, y: 0.5).applying(display)
            let viewPerImg = hypot(Double(p1.x - p0.x) * Double(viewSize.width), Double(p1.y - p0.y) * Double(viewSize.height))
            let fyView = Double(intr[0][0]) / imgW * viewPerImg
            DispatchQueue.main.async {
                self.fyView = fyView
                self.update(out, fy: fyView, now: now)
                self.busy = false
            }
        }
    }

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
        return m < 4.8 ? m : nil      // LiDAR 可靠範圍約 5 公尺
    }

    private func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b); if i.isNull { return 0 }
        let ia = i.width * i.height; return ia / (a.width * a.height + b.width * b.height - ia)
    }
    private func update(_ dets: [(CGRect, String, Double?)], fy: Double, now: Double) {
        var used = Set<Int>()
        let tms = Date().timeIntervalSince1970 * 1000
        var np = 0, nv = 0
        for (r, cls, lid) in dets {
            if cls == "person" { np += 1 } else { nv += 1 }
            var best: Int? = nil, bv: CGFloat = 0.2
            for (id, t) in tracks where !used.contains(id) && t.cls == cls { let v = iou(t.rect, r); if v > bv { bv = v; best = id } }
            let id: Int
            if let b = best { id = b } else { id = nextId; nextId += 1 }
            used.insert(id)
            var t = tracks[id] ?? PersonTrack(id: id, cls: cls, rect: r, lastSeen: now)
            t.rect = best == nil ? r : CGRect(x: t.rect.minX * 0.4 + r.minX * 0.6, y: t.rect.minY * 0.4 + r.minY * 0.6,
                                              width: t.rect.width * 0.4 + r.width * 0.6, height: t.rect.height * 0.4 + r.height * 0.6)
            t.lastSeen = now; t.hits += 1
            let pin = r.height > 4 ? fy * (cls == "person" ? 1.65 : 1.5) / Double(r.height) : 0
            let d = lid ?? pin
            t.lidar = lid != nil
            t.depth = t.depth == 0 ? d : 0.7 * t.depth + 0.3 * d
            t.hist.append((tms, Double(r.midY / max(r.height, 1))))
            if t.hist.count > 160 { t.hist.removeFirst(t.hist.count - 160) }
            tracks[id] = t
        }
        lastCount = (np, nv)
        tracks = tracks.filter { now - $0.value.lastSeen < 0.8 }
    }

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
