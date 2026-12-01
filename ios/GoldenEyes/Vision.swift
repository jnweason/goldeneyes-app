// 黃金瞳 iOS：裝置端人物偵測（Apple Vision，影像不離開手機）＋ 追蹤 ＋ 步態歷史
import Foundation
import Vision
import ARKit
import UIKit

struct PersonTrack {
    let id: Int
    var rect: CGRect                 // 螢幕座標（points）
    var lastSeen: Double             // 秒（CACurrentMediaTime）
    var hist: [(t: Double, y: Double)] = []   // (本機時間毫秒, 框中心 y ÷ 框高)
    var depth: Double = 0            // 針孔估距（公尺）
}

final class PersonDetector {
    private let queue = DispatchQueue(label: "ge.vision")
    private var busy = false
    private var lastRun = 0.0
    private var nextId = 1
    private(set) var tracks: [Int: PersonTrack] = [:]
    var interval = 0.12        // 約 8 fps

    /// 每幀呼叫；內部自動節流，在背景執行 Vision
    func process(frame: ARFrame, viewSize: CGSize) {
        let now = CACurrentMediaTime()
        guard !busy, now - lastRun >= interval, viewSize.width > 0 else { return }
        busy = true; lastRun = now
        let buffer = frame.capturedImage
        let display = frame.displayTransform(for: .portrait, viewportSize: viewSize)
        let intr = frame.camera.intrinsics
        let imgW = Double(frame.camera.imageResolution.width)
        queue.async { [weak self] in
            guard let self else { return }
            let req = VNDetectHumanRectanglesRequest()
            req.upperBodyOnly = false
            let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .right, options: [:])
            try? handler.perform([req])
            let obs = (req.results ?? []).filter { $0.confidence > 0.5 }
            // Vision 座標（直立影像、原點左下、正規化）→ 原始橫向影像正規化座標 → 螢幕座標
            let rects: [CGRect] = obs.map { o in
                let b = o.boundingBox
                func toView(_ px: CGFloat, _ pyBottom: CGFloat) -> CGPoint {
                    let pyTop = 1 - pyBottom
                    let raw = CGPoint(x: pyTop, y: 1 - px)              // 直立 → 橫向原始影像
                    let n = raw.applying(display)
                    return CGPoint(x: n.x * viewSize.width, y: n.y * viewSize.height)
                }
                let a = toView(b.minX, b.minY), c = toView(b.maxX, b.maxY)
                return CGRect(x: min(a.x, c.x), y: min(a.y, c.y), width: abs(c.x - a.x), height: abs(c.y - a.y))
            }
            // 螢幕上的垂直焦距（points）：原始影像 x 軸對應螢幕垂直方向
            let p0 = CGPoint(x: 0, y: 0.5).applying(display), p1 = CGPoint(x: 1, y: 0.5).applying(display)
            let viewPerImg = hypot(Double(p1.x - p0.x) * Double(viewSize.width), Double(p1.y - p0.y) * Double(viewSize.height))
            let fyView = Double(intr[0][0]) / imgW * viewPerImg
            DispatchQueue.main.async {
                self.update(rects: rects, fy: fyView, now: now)
                self.busy = false
            }
        }
    }

    private func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b); if i.isNull { return 0 }
        let ia = i.width * i.height; return ia / (a.width * a.height + b.width * b.height - ia)
    }
    private func update(rects: [CGRect], fy: Double, now: Double) {
        var used = Set<Int>()
        let tms = Date().timeIntervalSince1970 * 1000
        for r in rects {
            var best: Int? = nil, bv: CGFloat = 0.25
            for (id, t) in tracks where !used.contains(id) { let v = iou(t.rect, r); if v > bv { bv = v; best = id } }
            var id = 0
            if let b = best { id = b } else { id = nextId; nextId += 1 }
            used.insert(id)
            var t = tracks[id] ?? PersonTrack(id: id, rect: r, lastSeen: now)
            t.rect = r; t.lastSeen = now
            t.depth = r.height > 4 ? fy * 1.65 / Double(r.height) : 0
            t.hist.append((tms, Double(r.midY / max(r.height, 1))))
            if t.hist.count > 160 { t.hist.removeFirst(t.hist.count - 160) }
            tracks[id] = t
        }
        tracks = tracks.filter { now - $0.value.lastSeen < 1.0 }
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
