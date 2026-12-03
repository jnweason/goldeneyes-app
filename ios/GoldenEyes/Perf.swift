// 黃金瞳 iOS：效能監測（v1.5.4）
// 1. 主執行緒監測：背景執行緒每 50 ms 確認主執行緒是否有回應；卡住超過 100 ms 就記錄當時在執行哪一段
// 2. 各段耗時：感知運算（背景）、畫面更新（主執行緒）、同步解析、藍牙事件數
// 3. 介面反應：點按鈕到面板出現、面板內容出現所花的時間
// 結果顯示在「連線診斷 → 效能」
import Foundation
import QuartzCore
import UIKit

final class Perf {
    static let shared = Perf()
    private let lock = NSLock()
    private var _section = "閒置"
    /// 主執行緒目前在做什麼（只記錄字串，成本極低）
    var section: String {
        get { lock.lock(); defer { lock.unlock() }; return _section }
        set { lock.lock(); _section = newValue; lock.unlock() }
    }
    private(set) var stalls = 0
    private(set) var maxStallMs = 0.0
    private(set) var maxStallSection = ""
    private(set) var recent: [(ms: Double, sec: String, t: Date)] = []
    private var ema: [String: Double] = [:]
    private var peak: [String: Double] = [:]
    private var counters: [String: Int] = [:]
    private var rate: [String: Double] = [:]
    private var lastRateT = CACurrentMediaTime()
    private var started = false
    var tapT: CFTimeInterval = 0
    private(set) var panelOpenMs: Double = -1
    private(set) var panelContentMs: Double = -1
    var panelSource = "尚未載入"

    /// App 在前景才計算（背景時系統可能暫停 App，時間會失真）
    @Atomic var appActive = true
    func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.appActive = true }
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.appActive = false }
        let t = Thread { [weak self] in self?.watch() }
        t.name = "ge.watchdog"; t.qualityOfService = .utility
        t.start()
    }
    private func watch() {
        var waiting = false, sentAt: CFTimeInterval = 0, sec = ""
        var reported = false
        let pong = NSLock(); var answered = true
        while true {
            Thread.sleep(forTimeInterval: 0.05)
            let now = CACurrentMediaTime()
            pong.lock(); let ok = answered; pong.unlock()
            if ok {
                if waiting && reported {
                    let ms = (now - sentAt) * 1000
                    record(ms, sec)
                }
                waiting = true; reported = false; sentAt = now
                pong.lock(); answered = false; pong.unlock()
                DispatchQueue.main.async { pong.lock(); answered = true; pong.unlock() }
            } else if !reported, now - sentAt > 0.1 {
                reported = true; sec = section          // 卡住當下主執行緒在做的事
            }
            // 每秒更新事件速率
            if now - lastRateT >= 1 {
                lock.lock()
                for (k, v) in counters { rate[k] = Double(v) / (now - lastRateT) }
                counters = [:]; lastRateT = now
                lock.unlock()
            }
        }
    }
    private func record(_ ms: Double, _ sec: String) {
        if ms > 4000 || !appActive { return }   // App 在背景或被系統暫停後恢復，不算卡頓
        lock.lock(); defer { lock.unlock() }
        stalls += 1
        if ms > maxStallMs { maxStallMs = ms; maxStallSection = sec }
        recent.append((ms, sec, Date())); if recent.count > 8 { recent.removeFirst() }
    }
    /// 記錄一段工作的耗時（毫秒）
    func time(_ key: String, _ ms: Double) {
        if !appActive { return }
        lock.lock(); defer { lock.unlock() }
        ema[key] = (ema[key] ?? ms) * 0.9 + ms * 0.1
        peak[key] = max((peak[key] ?? 0) * 0.995, ms)
    }
    func count(_ key: String, _ n: Int = 1) { lock.lock(); counters[key, default: 0] += n; lock.unlock() }
    @discardableResult
    func measure<T>(_ key: String, _ f: () -> T) -> T {
        let t0 = CACurrentMediaTime(); let r = f(); time(key, (CACurrentMediaTime() - t0) * 1000); return r
    }
    func panelOpened() { if tapT > 0 { panelOpenMs = (CACurrentMediaTime() - tapT) * 1000 } }
    func panelContent() { if tapT > 0 { panelContentMs = (CACurrentMediaTime() - tapT) * 1000 } }
    func reset() { lock.lock(); stalls = 0; maxStallMs = 0; maxStallSection = ""; recent = []; lock.unlock() }

    /// 診斷頁的列（與其他診斷列格式相同）
    func rows() -> [[String: Any]] {
        func row(_ ok: Bool?, _ t: String, _ s: String = "") -> [String: Any] { ["ok": ok.map { $0 as Any } ?? NSNull(), "t": t, "s": s] }
        lock.lock(); defer { lock.unlock() }
        var out: [[String: Any]] = []
        let rs = recent.suffix(4).map { String(format: "%.0f ms（%@）", $0.ms, $0.sec) }.joined(separator: "、")
        out.append(row(stalls == 0 ? true : (maxStallMs < 250 ? nil : false),
                       stalls == 0 ? "主執行緒：沒有卡頓" : "主執行緒卡頓 \(stalls) 次，最久 \(Int(maxStallMs)) ms",
                       stalls == 0 ? "按鈕與畫面操作都即時回應（每 50 ms 檢查一次）" : "最久那次正在：\(maxStallSection)。最近：\(rs)"))
        func f(_ k: String) -> String { ema[k].map { String(format: "%.1f ms（最高 %.0f）", $0, peak[k] ?? $0) } ?? "—" }
        out.append(row((ema["畫面更新"] ?? 0) < 8, "主執行緒每幀：畫面更新 \(f("畫面更新"))", "標籤位置、附近清單、狀態列（目標 8 ms 以下）"))
        out.append(row(nil, "背景感知運算：\(f("感知運算"))", "人物追蹤、身分比對、聲波定位（在背景執行緒，不影響按鈕）"))
        out.append(row(nil, "同步資料處理：\(f("同步解析"))（其中 UWB \(f("UWB 維護"))、面板 \(f("面板準備"))）", "藍牙事件 \(Int(rate["藍牙事件"] ?? 0)) 次/秒（在背景處理）· 掉幀（感知來不及）\(Int(rate["感知略過"] ?? 0)) 次/秒"))
        out.append(row(panelOpenMs < 0 ? nil : panelOpenMs < 150,
                       panelOpenMs < 0 ? "面板反應：尚未量測" : String(format: "面板反應：點按 → 出現 %.0f ms · 內容 %@", panelOpenMs, panelContentMs < 0 ? "—" : String(format: "%.0f ms", panelContentMs)),
                       "面板來源：\(panelSource)"))
        return out
    }
}

/// 簡單的執行緒安全屬性
@propertyWrapper final class Atomic<T> {
    private var v: T; private let l = NSLock()
    init(wrappedValue: T) { v = wrappedValue }
    var wrappedValue: T { get { l.lock(); defer { l.unlock() }; return v } set { l.lock(); v = newValue; l.unlock() } }
}
