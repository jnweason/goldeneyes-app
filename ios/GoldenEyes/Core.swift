// 黃金瞳 iOS：設定、API、幾何與步態比對工具
import Foundation
import CoreLocation
import simd

// MARK: - 設定
enum Config {
    /// 預設伺服器（可在 App 內「伺服器設定」修改）
    static let defaultServer = "https://103-17-9-230.sslip.io/goldeneyes/"
    static var server: String {
        get { UserDefaults.standard.string(forKey: "ge.server") ?? defaultServer }
        set { UserDefaults.standard.set(newValue.hasSuffix("/") ? newValue : newValue + "/", forKey: "ge.server") }
    }
    static var token: String? {
        get { UserDefaults.standard.string(forKey: "ge.token") }
        set { UserDefaults.standard.set(newValue, forKey: "ge.token") }
    }
    static let version = "1.5.10"
    /// 背景執行（螢幕關閉、使用其他 App 時仍讓附近的人辨識你）：預設允許
    static var bgAllowed: Bool {
        get { UserDefaults.standard.object(forKey: "ge.bg") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ge.bg") }
    }
}

// MARK: - 伺服器回應時間統計（最近 20 次同步）
final class NetStats {
    static let shared = NetStats()
    private(set) var total: [Double] = [], srv: [Double] = []
    private var n = 0
    func add(_ ms: Double, _ s: Double?) {
        n += 1; if n == 1 { return }      // 第一次含 TLS 握手，不列入
        total.append(ms); if total.count > 20 { total.removeFirst() }
        if let s { srv.append(s); if srv.count > 20 { srv.removeFirst() } }
    }
    var avg: Double? { total.isEmpty ? nil : total.reduce(0, +) / Double(total.count) }
    var srvAvg: Double? { srv.isEmpty ? nil : srv.reduce(0, +) / Double(srv.count) }
    /// 中位數：不受偶發的行動網路喚醒延遲影響
    var median: Double? { total.isEmpty ? nil : total.sorted()[total.count / 2] }
    var last: Double? { total.last }
    var dict: [String: Any] {
        guard let a = avg else { return [:] }
        var d: [String: Any] = ["avg": a, "median": median ?? a, "min": total.min() ?? a, "max": total.max() ?? a, "count": total.count]
        if let s = srvAvg { d["srv"] = s }
        return d
    }
}

// MARK: - API
enum APIError: LocalizedError {
    case server(String), unauthorized, network(String)
    var errorDescription: String? {
        switch self {
        case .server(let m): return m
        case .unauthorized: return "登入已失效，請重新登入"
        case .network(let m): return "網路錯誤：\(m)"
        }
    }
}

final class API {
    static let shared = API()
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 12
        return URLSession(configuration: c)
    }()

    func call(_ action: String, _ body: [String: Any] = [:]) async throws -> Any {
        guard let url = URL(string: Config.server + "api/?a=" + action) else { throw APIError.network("伺服器網址錯誤") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let t = Config.token { req.setValue(t, forHTTPHeaderField: "X-Token") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data, resp: URLResponse
        let t0 = Date()
        do { (data, resp) = try await session.data(for: req) } catch { throw APIError.network(error.localizedDescription) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw APIError.network("伺服器回應異常（\(code)）") }
        if action == "sync" { NetStats.shared.add(Date().timeIntervalSince(t0) * 1000, (obj["srv_ms"] as? NSNumber)?.doubleValue) }
        if (obj["ok"] as? Bool) == true { return obj["data"] ?? NSNull() }
        if code == 401 { throw APIError.unauthorized }
        throw APIError.server(obj["error"] as? String ?? "發生錯誤")
    }
}

// MARK: - 附近對象（伺服器 sync 回傳）
struct Entity {
    let id: String
    let kind: String          // person / vehicle / device / merchant / building / sos
    let ref: Int
    let name: String
    let text: String
    let lat: Double
    let lon: Double
    let acc: Double
    let uwb: Bool
    let platform: String
    let bleEid: Int?
    let motion: [Double]?
    let motionT: Double?      // 伺服器時間（毫秒）
    let floorLabel: String?
    let raw: [String: Any]
    let recvAt = Date()
    var speed: Double { (raw["speed"] as? NSNumber)?.doubleValue ?? 0 }
    var heading: Double? { (raw["heading"] as? NSNumber)?.doubleValue }
    var age: Double { (raw["age"] as? NSNumber)?.doubleValue ?? 0 }

    init?(_ d: [String: Any]) {
        guard let id = d["id"] as? String, let kind = d["kind"] as? String,
              let lat = (d["lat"] as? NSNumber)?.doubleValue, let lon = (d["lon"] as? NSNumber)?.doubleValue else { return nil }
        self.id = id; self.kind = kind; self.lat = lat; self.lon = lon
        self.ref = (d["ref"] as? NSNumber)?.intValue ?? 0
        self.name = d["name"] as? String ?? "?"
        self.text = d["text"] as? String ?? ""
        self.acc = (d["acc"] as? NSNumber)?.doubleValue ?? 20
        self.uwb = ((d["uwb"] as? NSNumber)?.intValue ?? 0) == 1
        self.platform = d["platform"] as? String ?? "web"
        self.bleEid = (d["ble_eid"] as? NSNumber)?.intValue
        if let m = d["motion"] as? String { self.motion = m.split(separator: ",").compactMap { Double($0) }.map { $0 / 10.0 } } else { self.motion = nil }
        self.motionT = (d["motion_t"] as? NSNumber)?.doubleValue
        self.floorLabel = d["floor_label"] as? String
        self.raw = d
    }
    var movable: Bool { kind == "person" || kind == "vehicle" || kind == "device" }
    var isFriend: Bool { ((raw["friend"] as? NSNumber)?.intValue ?? 0) == 1 }
    /// 標籤第二行顯示的訊息
    var bubbleMessage: String {
        switch kind {
        case "merchant":
            if !text.isEmpty { return text }
            if let r = (raw["rating"] as? NSNumber)?.doubleValue { return "★\(r)（\((raw["reviews"] as? NSNumber)?.intValue ?? 0)）" }
            return "店家"
        case "building": return "\((raw["people"] as? NSNumber)?.intValue ?? 0) 人在內" + (((raw["sos"] as? NSNumber)?.intValue ?? 0) > 0 ? " · ⚠ 求救" : "")
        case "sos": return text.isEmpty ? "求救中" : text
        default: return (floorLabel.map { $0 + " · " } ?? "") + text
        }
    }
}

// MARK: - 地理
enum Geo {
    static func distance(_ a1: Double, _ o1: Double, _ a2: Double, _ o2: Double) -> Double {
        let p1 = a1 * .pi / 180, p2 = a2 * .pi / 180, dp = p2 - p1, dl = (o2 - o1) * .pi / 180
        let h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * 6371008.8 * asin(min(1, sqrt(h)))
    }
    static func bearing(_ a1: Double, _ o1: Double, _ a2: Double, _ o2: Double) -> Double {
        let p1 = a1 * .pi / 180, p2 = a2 * .pi / 180, dl = (o2 - o1) * .pi / 180
        let y = sin(dl) * cos(p2), x = cos(p1) * sin(p2) - sin(p1) * cos(p2) * cos(dl)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
    static func angDiff(_ a: Double, _ b: Double) -> Double {
        var d = (a - b).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }; if d < -180 { d += 360 }
        return d
    }
}

// MARK: - 氣泡縮放（設計書 3.3）
enum BubbleMath {
    static func effD(_ d: Double, _ zoom: Double = 1) -> Double { max(d / pow(zoom, 0.85), 0.5) }
    static func scale(_ de: Double) -> Double { max(0.52, min(1.45, pow(10 / de, 0.62))) }
    static func opacity(_ de: Double) -> Double { max(0.72, min(1, 1 - (de - 5) * 0.008)) }
    static func nextLod(_ d: Double, _ p: Int?) -> Int {
        let H = 0.12
        guard let p = p else { return d < 8 ? 1 : (d <= 25 ? 2 : 3) }
        if p == 1 { return d < 8 * (1 + H) ? 1 : (d <= 25 * (1 + H) ? 2 : 3) }
        if p == 2 { return d < 8 * (1 - H) ? 1 : (d > 25 * (1 + H) ? 3 : 2) }
        return d < 8 * (1 - H) ? 1 : (d < 25 * (1 - H) ? 2 : 3)
    }
}

// MARK: - 步態比對（與 Python 模擬驗證版一致：fusion/gait_sim.py）
enum Gait {
    static let fs = 10.0, n = 40
    static let accGate = 0.5, boxGate = 0.012, freqTol = 0.35

    /// 以 DFT 做 1.0～3.2 Hz 帶通（N = 40，直接運算即可）
    static func bandpass(_ x: [Double]) -> [Double] {
        let N = x.count; guard N > 4 else { return x }
        let mean = x.reduce(0, +) / Double(N)
        let v = x.map { $0 - mean }
        var re = [Double](repeating: 0, count: N / 2 + 1), im = re
        for k in 0...(N / 2) {
            let f = Double(k) * fs / Double(N)
            if f < 1.0 || f > 3.2 { continue }
            var r = 0.0, i = 0.0
            for t in 0..<N { let a = -2 * Double.pi * Double(k * t) / Double(N); r += v[t] * cos(a); i += v[t] * sin(a) }
            re[k] = r; im[k] = i
        }
        var out = [Double](repeating: 0, count: N)
        for t in 0..<N {
            var s = 0.0
            for k in 0...(N / 2) where re[k] != 0 || im[k] != 0 {
                let w = (k == 0 || (N % 2 == 0 && k == N / 2)) ? 1.0 : 2.0
                let a = 2 * Double.pi * Double(k * t) / Double(N)
                s += w * (re[k] * cos(a) - im[k] * sin(a))
            }
            out[t] = s / Double(N)
        }
        return out
    }
    static func rms(_ x: [Double]) -> Double { sqrt(x.map { $0 * $0 }.reduce(0, +) / Double(max(1, x.count))) }
    static func domFreq(_ x: [Double]) -> Double {
        let M = 256; var best = 0.0, bf = 0.0
        for k in 1..<(M / 2) {
            let f = Double(k) * fs / Double(M); if f < 0.8 || f > 3.5 { continue }
            var r = 0.0, i = 0.0
            for t in 0..<x.count { let a = -2 * Double.pi * Double(k * t) / Double(M); r += x[t] * cos(a); i += x[t] * sin(a) }
            let p = r * r + i * i; if p > best { best = p; bf = f }
        }
        return bf
    }
    static func corr(_ u: ArraySlice<Double>, _ v: ArraySlice<Double>) -> Double {
        let a = Array(u), b = Array(v); let n = Double(a.count); guard n > 5 else { return -1 }
        let ma = a.reduce(0, +) / n, mb = b.reduce(0, +) / n
        var sab = 0.0, saa = 0.0, sbb = 0.0
        for i in 0..<a.count { let x = a[i] - ma, y = b[i] - mb; sab += x * y; saa += x * x; sbb += y * y }
        return saa < 1e-12 || sbb < 1e-12 ? -1 : sab / sqrt(saa * sbb)
    }
    /// acc：對方手機垂直加速度（向上為正，m/s²）；boxY：畫面人物框中心 y ÷ 框高（向下為正）
    /// 回傳 nil = 沒在走路，無證據；否則 -1～1，越大越可能是同一人
    static func score(acc: [Double], boxY: [Double]) -> Double? {
        guard acc.count == n, boxY.count == n else { return nil }
        let a = bandpass(acc), y = bandpass(boxY)
        if rms(a) < accGate || rms(y) < boxGate { return nil }
        if abs(domFreq(a) - domFreq(y)) > freqTol { return -0.5 }
        var best = -1.0
        for lag in -4...4 {
            let c = lag >= 0 ? corr(a[lag...], y[0..<(n - lag)]) : corr(a[0..<(n + lag)], y[(-lag)...])
            best = max(best, c)
        }
        return best
    }
}
