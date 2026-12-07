// 黃金瞳 iOS：GE-Sonar 聲波雙向測距（v1.5）
//
// 為什麼需要：室內 GPS 誤差 10–100 m 以上，藍牙只能估「大概幾公尺」且沒有方向；
// iPhone 與 Android 之間沒有 UWB 互通。GE-Sonar 用手機本身的喇叭與麥克風，量出兩支手機之間的距離（公分級）。
//
// 原理（雙向到達時間差，不需要兩支手機時鐘同步）：
//   A 發出上掃頻聲波（17.0–18.3 kHz，0.03 秒）→ A、B 的麥克風各自記下收到的樣本位置 a1、b1
//   B 收到後發出下掃頻聲波（19.8–18.5 kHz）→ A、B 各自記下 a2、b2
//   距離 = 聲速 / 2 × [(a2 − a1) − (b2 − b1)] / 取樣率 ＋ 喇叭到麥克風的固定偏差
//   硬體延遲、時鐘差都會在相減時消掉。聲波能穿過衣服、包包，手機放口袋也能量。
//
// 偵測：複數（解析）匹配濾波 → 包絡線 → 取「最早出現的強峰」（直達路徑，避開牆面反射）→ 拋物線內插到次樣本
// 隱私：麥克風聲音只在手機內做數學比對，不錄音、不上傳，只傳送樣本位置數字。
import Foundation
import AVFoundation
import Accelerate

final class SonarEngine {
    static let shared = SonarEngine()
    static let c = 343.0                       // 聲速 m/s（約 20°C）
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private(set) var running = false
    private(set) var fs: Double = 48000
    private var ring: [Float] = []
    private var ringCap = 0
    private var written: Int64 = 0
    private let lock = NSLock()
    private(set) var error: String?
    private var tUpR: [Float] = [], tUpI: [Float] = [], tDnR: [Float] = [], tDnI: [Float] = []
    private var bufUp: AVAudioPCMBuffer?, bufDn: AVAudioPCMBuffer?
    private(set) var level: Float = 0           // 麥克風音量（診斷用）
    private var observers: [NSObjectProtocol] = []

    static let dur = 0.03
    static let up = (f0: 17000.0, f1: 18300.0)    // 發起方
    static let dn = (f0: 19800.0, f1: 18500.0)    // 回應方

    private func makeChirp(_ f0: Double, _ f1: Double) -> (re: [Float], im: [Float]) {
        let n = Int(SonarEngine.dur * fs)
        var re = [Float](repeating: 0, count: n), im = re
        let r = max(1, Int(Double(n) * 0.1))
        for i in 0..<n {
            let t = Double(i) / fs
            let ph = 2 * Double.pi * (f0 * t + (f1 - f0) * t * t / (2 * SonarEngine.dur))
            var w = 1.0
            if i < r { w = 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(r)) }
            else if i >= n - r { w = 0.5 - 0.5 * cos(Double.pi * Double(n - 1 - i) / Double(r)) }
            re[i] = Float(sin(ph) * w); im[i] = Float(-cos(ph) * w)
        }
        return (re, im)
    }

    @discardableResult
    func start() -> Bool {
        if running { return true }
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try? s.setPreferredSampleRate(48000)
            // v1.5.9：iOS 預設在「錄音中」會把系統提示音與震動全部靜音（聲波測距一直在錄音 → 收到訊息沒聲音也沒震動）
            if #available(iOS 13.0, *) { try? s.setAllowHapticsAndSystemSoundsDuringRecording(true) }
            try s.setActive(true)
        } catch { self.error = "音訊無法啟動：\(error.localizedDescription)"; return false }
        let input = engine.inputNode
        let inFmt = input.outputFormat(forBus: 0)
        guard inFmt.sampleRate > 8000, inFmt.channelCount > 0 else { error = "沒有麥克風輸入（請允許麥克風權限）"; return false }
        fs = inFmt.sampleRate
        ringCap = Int(fs * 3)
        ring = [Float](repeating: 0, count: ringCap)
        let u = makeChirp(SonarEngine.up.f0, SonarEngine.up.f1), d = makeChirp(SonarEngine.dn.f0, SonarEngine.dn.f1)
        tUpR = u.re; tUpI = u.im; tDnR = d.re; tDnI = d.im
        dspLock.lock(); specCache = [:]; dspLock.unlock()
        guard let outFmt = AVAudioFormat(standardFormatWithSampleRate: fs, channels: 1) else { error = "音訊格式錯誤"; return false }
        func pcm(_ x: [Float]) -> AVAudioPCMBuffer? {
            guard let b = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(x.count)), let ch = b.floatChannelData?[0] else { return nil }
            for i in 0..<x.count { ch[i] = x[i] * 0.95 }
            b.frameLength = AVAudioFrameCount(x.count); return b
        }
        bufUp = pcm(u.re); bufDn = pcm(d.re)
        if player.engine == nil { engine.attach(player) }
        engine.connect(player, to: engine.mainMixerNode, format: outFmt)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inFmt) { [weak self] b, _ in self?.append(b) }
        do { try engine.start() } catch { self.error = "音訊引擎無法啟動：\(error.localizedDescription)"; input.removeTap(onBus: 0); return false }
        player.play()
        running = true; error = nil
        if observers.isEmpty {
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
                guard let self, let v = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, let t = AVAudioSession.InterruptionType(rawValue: v) else { return }
                if t == .began { self.running = false } else { self.restart() }
            })
            observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in self?.restart() })
        }
        return true
    }
    private func restart() {
        engine.stop(); engine.inputNode.removeTap(onBus: 0); running = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in _ = self?.start() }
    }
    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0); player.stop(); engine.stop(); running = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func append(_ b: AVAudioPCMBuffer) {
        guard let ch = b.floatChannelData?[0] else { return }
        let n = Int(b.frameLength)
        var peak: Float = 0
        lock.lock()
        var w = Int(written % Int64(ringCap))
        for i in 0..<n { let v = ch[i]; ring[w] = v; w += 1; if w == ringCap { w = 0 }; if abs(v) > peak { peak = abs(v) } }
        written += Int64(n)
        lock.unlock()
        level = 0.9 * level + 0.1 * peak
    }
    /// 目前已收到的總樣本數（時間軸）
    var now: Int64 { lock.lock(); defer { lock.unlock() }; return written }

    /// 播放聲波，回傳播放當下的樣本位置（只作為搜尋範圍參考，真正時間以麥克風收到為準）
    @discardableResult
    func emit(up: Bool) -> Int64 {
        let at = now
        if let b = up ? bufUp : bufDn { player.scheduleBuffer(b, at: nil, options: [], completionHandler: nil); if !player.isPlaying { player.play() } }
        return at
    }

    // MARK: FFT 匹配濾波
    private var fftSetup: FFTSetup? = vDSP_create_fftsetup(17, FFTRadix(kFFTRadix2))
    private var specCache: [Int: (re: [Float], im: [Float])] = [:]
    private let dspLock = NSLock()
    /// 模板頻譜 W = conj(FFT(實部模板)) + i·conj(FFT(虛部模板))，相關結果 = IFFT(X·W)
    private func templateSpectrum(up: Bool, log2n: Int) -> (re: [Float], im: [Float])? {
        let key = log2n * 2 + (up ? 1 : 0)
        if let c = specCache[key] { return c }
        guard let setup = fftSetup else { return nil }
        let n = 1 << log2n
        let tr = up ? tUpR : tDnR, ti = up ? tUpI : tDnI
        var aR = [Float](repeating: 0, count: n), aI = [Float](repeating: 0, count: n)
        var bR = [Float](repeating: 0, count: n), bI = [Float](repeating: 0, count: n)
        for i in 0..<tr.count { aR[i] = tr[i]; bR[i] = ti[i] }
        aR.withUnsafeMutableBufferPointer { r in aI.withUnsafeMutableBufferPointer { im in
            var sc = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
            vDSP_fft_zip(setup, &sc, 1, vDSP_Length(log2n), FFTDirection(kFFTDirection_Forward)) } }
        bR.withUnsafeMutableBufferPointer { r in bI.withUnsafeMutableBufferPointer { im in
            var sc = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
            vDSP_fft_zip(setup, &sc, 1, vDSP_Length(log2n), FFTDirection(kFFTDirection_Forward)) } }
        var wR = [Float](repeating: 0, count: n), wI = [Float](repeating: 0, count: n)
        for k in 0..<n { wR[k] = aR[k] + bI[k]; wI[k] = bR[k] - aI[k] }
        specCache[key] = (wR, wI)
        return (wR, wI)
    }
    private func fftEnvelope(seg: [Float], up: Bool, outCount N: Int) -> [Float]? {
        dspLock.lock(); defer { dspLock.unlock() }
        let P = (up ? tUpR : tDnR).count
        var log2n = 10
        while (1 << log2n) < seg.count + P { log2n += 1 }
        guard log2n <= 17, let setup = fftSetup, let w = templateSpectrum(up: up, log2n: log2n) else { return nil }
        let n = 1 << log2n
        var xr = [Float](repeating: 0, count: n), xi = [Float](repeating: 0, count: n)
        for i in 0..<seg.count { xr[i] = seg[i] }
        xr.withUnsafeMutableBufferPointer { r in xi.withUnsafeMutableBufferPointer { im in
            var sc = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
            vDSP_fft_zip(setup, &sc, 1, vDSP_Length(log2n), FFTDirection(kFFTDirection_Forward))
            let rp = r.baseAddress!, ip = im.baseAddress!
            for k in 0..<n {
                let a = rp[k], b = ip[k], c = w.re[k], d = w.im[k]
                rp[k] = a * c - b * d; ip[k] = a * d + b * c
            }
            vDSP_fft_zip(setup, &sc, 1, vDSP_Length(log2n), FFTDirection(kFFTDirection_Inverse))
        } }
        var env = [Float](repeating: 0, count: N)
        for i in 0..<N { env[i] = (xr[i] * xr[i] + xi[i] * xi[i]).squareRoot() }
        return env
    }

    /// 在 [from, to) 樣本範圍內尋找聲波，回傳開始位置（次樣本精度）與訊噪比
    func detect(up: Bool, from: Int64, to: Int64) -> (pos: Double, snr: Float)? {
        let tr = up ? tUpR : tDnR, ti = up ? tUpI : tDnI
        let P = tr.count
        lock.lock()
        let start = max(from, written - Int64(ringCap) + 1), end = min(to + Int64(P), written)
        guard end - start > Int64(P * 2) else { lock.unlock(); return nil }
        let L = Int(end - start)
        var seg = [Float](repeating: 0, count: L)
        var r = Int(start % Int64(ringCap))
        for i in 0..<L { seg[i] = ring[r]; r += 1; if r == ringCap { r = 0 } }
        lock.unlock()
        let N = L - P + 1
        // v1.5.3：改用 FFT 計算匹配濾波（原本直接卷積每次約 1 億次乘法，持續佔滿 CPU 造成介面卡頓；FFT 快 50 倍以上）
        guard let env = fftEnvelope(seg: seg, up: up, outCount: N) else { return nil }
        var M: Float = 0; var k: vDSP_Length = 0
        vDSP_maxvi(env, 1, &M, &k, vDSP_Length(N))
        var sorted = env; sorted.sort()
        let med = max(1e-9, sorted[N / 2])
        let snr = M / med
        guard snr > 10 else { return nil }
        // 最早的強峰＝直達路徑（之前 60 ms 內，達到最大值 25% 且高於雜訊 8 倍的第一個局部峰）
        let th = max(0.25 * M, 8 * med)
        var j = Int(k)
        let lo = max(1, Int(k) - Int(0.06 * fs))
        if lo <= Int(k) {
            for i in lo...Int(k) where env[i] >= th && env[i] >= env[i - 1] && (i + 1 >= N || env[i] >= env[i + 1]) { j = i; break }
        }
        var d = 0.0
        if j > 0 && j < N - 1 {
            let a = Double(env[j - 1]), b = Double(env[j]), c = Double(env[j + 1])
            let den = a - 2 * b + c
            if abs(den) > 1e-12 { d = max(-0.5, min(0.5, 0.5 * (a - c) / den)) }
        }
        return (Double(start) + Double(j) + d, snr)
    }
}

/// 測距協調（透過即時推播中繼，延遲只有網路單程）
final class SonarLink {
    let eng = SonarEngine.shared
    var send: ((Int, [String: Any]) -> Void)?
    var onRange: ((Int, Double) -> Void)?
    var onFail: ((Int) -> Void)?
    private(set) var busy = false
    private let q = DispatchQueue(label: "ge.sonar", qos: .userInitiated)
    private var cur: (peer: Int, sid: Int, emitted: Int64, a1: Double?, a2: Double?, dB: Double?, t0: Date)?
    private(set) var stats = (ok: 0, fail: 0, served: 0)
    var lastRange: [Int: (d: Double, t: Date)] = [:]
    /// 每位對象最近一次失敗的原因（診斷用）
    private(set) var lastFail: [Int: String] = [:]

    // MARK: 發起方
    func range(peer: Int) {
        guard !busy, eng.running else { return }
        busy = true
        let sid = Int.random(in: 1...999_999)
        cur = (peer, sid, 0, nil, nil, nil, Date())
        send?(peer, ["k": "sq", "sid": sid])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, let c = self.cur, c.sid == sid, c.emitted == 0 else { return }
            self.finish(ok: false, why: "對方沒有回覆（對方 App 未開啟、版本太舊或沒有即時推播）")
        }
    }
    private func finish(ok: Bool, why: String = "") {
        if let c = cur, !ok { stats.fail += 1; lastFail[c.peer] = why; onFail?(c.peer) }
        cur = nil; busy = false
    }
    /// 等自己發出的聲波出現在麥克風資料中。
    /// iOS 麥克風資料約每 0.1 秒才送來一批（與要求的 bufferSize 無關），所以不能「固定等 0.12 秒」就找，要輪詢直到找到。
    func awaitOwn(up: Bool, e: Int64, done: @escaping (Double?) -> Void) {
        let fs = eng.fs
        let until = Date(timeIntervalSinceNow: 1.0)
        func step() {
            q.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                guard let self else { return }
                let now = self.eng.now
                if now > e + Int64(0.08 * fs),
                   let r = self.eng.detect(up: up, from: e - Int64(0.05 * fs), to: min(now - Int64(0.04 * fs), e + Int64(0.7 * fs))),
                   r.pos < Double(now) - 0.045 * fs { done(r.pos); return }
                if Date() > until || now > e + Int64(1.0 * fs) { done(nil); return }
                step()
            }
        }
        step()
    }
    private func tryCompute() {
        guard let c = cur, let a1 = c.a1, let a2 = c.a2, let dB = c.dB else { return }
        let d = SonarEngine.c / 2 * ((a2 - a1) - dB) / eng.fs + 0.13
        if d > 0.05 && d < 60 { stats.ok += 1; lastFail[c.peer] = nil; lastRange[c.peer] = (d, Date()); onRange?(c.peer, max(0.1, d)); cur = nil; busy = false }
        else { finish(ok: false, why: String(format: "計算結果異常（%.2f m）", d)) }
    }

    // MARK: 訊息處理（主執行緒）
    func handle(from: Int, data: [String: Any]) {
        guard let k = data["k"] as? String, let sid = (data["sid"] as? NSNumber)?.intValue else { return }
        switch k {
        case "sq": respond(to: from, sid: sid)
        case "sr":
            guard var c = cur, c.sid == sid, c.peer == from else { return }
            if ((data["ok"] as? NSNumber)?.intValue ?? 0) != 1 { finish(ok: false, why: (data["why"] as? String).map { "對方無法回應：\($0)" } ?? "對方忙碌或麥克風未啟動"); return }
            let fs = eng.fs
            let e = eng.emit(up: true)
            c.emitted = e; cur = c
            // 找自己的聲波（a1），再輪詢對方的回應聲波（a2）
            _ = fs
            awaitOwn(up: true, e: e) { [weak self] a1 in
                DispatchQueue.main.async {
                    guard let self, var c = self.cur, c.sid == sid else { return }
                    guard let a1 else { self.finish(ok: false, why: "自己的麥克風沒聽到自己的聲波（喇叭被遮住、音量被系統限制或藍牙耳機已連線）"); return }
                    c.a1 = a1; self.cur = c
                    self.pollResponse(sid: sid, a1: a1, deadline: Date().addingTimeInterval(1.5))
                }
            }
        case "sx":
            guard var c = cur, c.sid == sid, c.peer == from else { return }
            guard let d = (data["d"] as? NSNumber)?.doubleValue else { finish(ok: false, why: (data["why"] as? String).map { "對方：\($0)" } ?? "對方沒聽到我的聲波"); return }
            c.dB = d; cur = c; tryCompute()
        default: break
        }
    }
    private func pollResponse(sid: Int, a1: Double, deadline: Date) {
        let fs = eng.fs
        q.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            guard let self else { return }
            let now = self.eng.now
            // 只搜尋最近 0.35 秒（滑動視窗，省電）；峰值前需保留 65 ms 才能確認是「最早」的直達波
            let minStart = Int64(a1) + Int64(0.035 * fs)
            let from = max(minStart, now - Int64(0.35 * fs))
            let r = self.eng.detect(up: false, from: from, to: now - Int64(0.04 * fs))
            let valid = r.map { $0.pos < Double(now) - 0.045 * fs && (from == minStart || $0.pos - Double(from) > 0.065 * fs) } ?? false
            DispatchQueue.main.async {
                guard var c = self.cur, c.sid == sid else { return }
                if valid, let r { c.a2 = r.pos; self.cur = c; self.tryCompute(); return }
                if Date() > deadline { self.finish(ok: false, why: c.dB == nil ? "沒聽到對方的回應聲波" : "沒聽到對方的回應聲波（對方有收到我的）"); return }
                self.pollResponse(sid: sid, a1: a1, deadline: deadline)
            }
        }
    }

    // MARK: 回應方（前景、背景皆可）
    private var serving: Int?
    private func respond(to peer: Int, sid: Int) {
        guard eng.running, !busy, serving == nil else {
            send?(peer, ["k": "sr", "sid": sid, "ok": 0, "why": !eng.running ? (eng.error ?? "麥克風未啟動") : "正在與其他人測距"]); return
        }
        serving = sid
        let fs = eng.fs
        let start = eng.now - Int64(0.06 * fs)
        send?(peer, ["k": "sr", "sid": sid, "ok": 1])
        let deadline = Date().addingTimeInterval(1.5)
        func poll() {
            q.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                let now = self.eng.now
                let from = max(start, now - Int64(0.35 * fs))
                let r = self.eng.detect(up: true, from: from, to: now - Int64(0.04 * fs))
                if let b1 = r?.pos, b1 < Double(now) - 0.045 * fs, from == start || b1 - Double(from) > 0.065 * fs {
                    DispatchQueue.main.async {
                        let e = self.eng.emit(up: false)
                        self.awaitOwn(up: false, e: e) { b2 in
                            DispatchQueue.main.async {
                                if let b2 { self.send?(peer, ["k": "sx", "sid": sid, "d": b2 - b1]); self.stats.served += 1 }
                                else { self.send?(peer, ["k": "sx", "sid": sid, "why": "麥克風沒聽到自己的回應聲波"]) }
                                self.serving = nil
                            }
                        }
                    }
                    return
                }
                if Date() > deadline { DispatchQueue.main.async { self.send?(peer, ["k": "sx", "sid": sid, "why": "沒聽到你的聲波"]); self.serving = nil }; return }
                poll()
            }
        }
        poll()
    }
}
