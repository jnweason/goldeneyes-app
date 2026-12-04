// 黃金瞳 iOS：UWB 精準測距測向（NearbyInteraction ＋ ARKit 相機輔助）
// 每位對方建立一個 NISession，透過伺服器交換 discovery token；
// 相機輔助（iOS 16+）收斂後，系統直接給出對方在 AR 世界中的 3D 位置。
// v1.2：完整狀態追蹤與診斷、相機輔助失敗自動降級、以藍牙判斷「就在附近」避免室內 GPS 誤差排除對方。
import Foundation
import NearbyInteraction
import ARKit
import simd

struct UWBReading {
    var distance: Float?
    var direction: simd_float3?          // 裝置座標：x 右、y 上、z 指向使用者（螢幕外）
    var horizontalAngle: Float?          // 相機輔助時的水平角（弧度）
    var world: simd_float4x4?            // 相機輔助：對方在 AR 世界中的位置
    var t: Date
    var converged: Bool
}

/// 每位對方的連線狀態（顯示在連線診斷）
struct UWBPeerState {
    var tokenSent: Date?
    var tokenRecv: Date?
    var sendError: String?
    var running = false
    var camera = true
    var lastError: String?
    var convergence = ""
    var updates = 0
}

final class UWBManager: NSObject, NISessionDelegate {
    static var supported: Bool {
        if #available(iOS 16.0, *) { return NISession.deviceCapabilities.supportsPreciseDistanceMeasurement }
        return NISession.isSupported
    }
    static var supportsCamera: Bool {
        if #available(iOS 16.0, *) { return NISession.deviceCapabilities.supportsCameraAssistance }
        return false
    }
    static var supportsDirection: Bool {
        if #available(iOS 16.0, *) { return NISession.deviceCapabilities.supportsDirectionMeasurement }
        return true
    }

    weak var arSession: ARSession?
    // v1.5.6：UWB 全部在獨立執行緒處理。建立 NISession、取得金鑰（discoveryToken）都可能等系統服務好幾秒，
    // 以前在主執行緒做：效能診斷顯示每次同步卡 1.5 秒、最久 4.9 秒，畫面標籤因此凍結、按鈕沒反應。
    private let q = DispatchQueue(label: "ge.uwb", qos: .userInitiated)
    // 以下只在 q 上使用
    private var sessions: [Int: NISession] = [:]       // 對方 user id → session
    private var peerOf: [ObjectIdentifier: Int] = [:]
    private var peerToken: [Int: NIDiscoveryToken] = [:]
    private var st: [Int: UWBPeerState] = [:]
    private var rd: [Int: UWBReading] = [:]
    private var denied = false
    private var publishPending = false
    // 主執行緒讀取用（由 q 發布）
    private(set) var state: [Int: UWBPeerState] = [:]
    private(set) var readings: [Int: UWBReading] = [:]
    private(set) var permissionDenied = false
    var maxPeers = 8
    var onLog: ((String) -> Void)?

    /// 把最新狀態交給主執行緒（合併成最多每 30 ms 一次）
    private func publish() {
        guard !publishPending else { return }
        publishPending = true
        q.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self else { return }
            self.publishPending = false
            let a = self.st, b = self.rd, c = self.denied
            DispatchQueue.main.async { self.state = a; self.readings = b; self.permissionDenied = c }
        }
    }
    private func log(_ m: String) { DispatchQueue.main.async { self.onLog?(m) } }

    // MARK: 依附近名單維護 session（只對有 UWB 的 iPhone 建立）
    /// near：藍牙已偵測到（一定在 UWB 範圍內）的對象
    func maintain(candidates: [Entity], myDistance: (Entity) -> Double, near: Set<Int>) {
        guard UWBManager.supported, !permissionDenied else { return }
        let want = Array(candidates
            .filter { $0.uwb && $0.platform == "ios" && $0.movable && (near.contains($0.ref) || myDistance($0) < 120) }
            .sorted { (near.contains($0.ref) ? 0 : myDistance($0)) < (near.contains($1.ref) ? 0 : myDistance($1)) }
            .prefix(maxPeers).map { $0.ref })
        q.async { [weak self] in self?.maintainQ(want) }
    }
    private func maintainQ(_ want: [Int]) {
        guard !denied else { return }
        for (peer, s) in sessions where !want.contains(peer) {
            s.invalidate(); sessions[peer] = nil; peerToken[peer] = nil; rd[peer] = nil; st[peer] = nil
        }
        for peer in want {
            if sessions[peer] == nil { _ = ensureSession(peer) }
            let ps = st[peer] ?? UWBPeerState()
            // 尚未測距成功：每 5 秒重送我的 token（對方可能剛上線、剛重開 App）
            let fresh = rd[peer].map { Date().timeIntervalSince($0.t) < 4 } ?? false
            if !fresh, Date().timeIntervalSince(ps.tokenSent ?? .distantPast) > 5 { sendToken(peer) }
        }
        publish()
    }

    @discardableResult
    private func ensureSession(_ peer: Int) -> NISession {
        if let s = sessions[peer] { return s }
        let s = NISession()
        s.delegateQueue = q
        s.delegate = self
        var st = st[peer] ?? UWBPeerState()
        if #available(iOS 16.0, *), UWBManager.supportsCamera, st.camera, let ar = arSession { s.setARSession(ar) } else { st.camera = false }
        st[peer] = st
        sessions[peer] = s; peerOf[ObjectIdentifier(s)] = peer
        if let tok = peerToken[peer] { run(peer, tok) }
        return s
    }

    private func sendToken(_ peer: Int) {
        guard let s = sessions[peer], let tok = s.discoveryToken,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: tok, requiringSecureCoding: true) else { return }
        st[peer, default: UWBPeerState()].tokenSent = Date()
        Task {
            do { _ = try await API.shared.call("uwb_send", ["to": peer, "kind": "ni_token", "payload": data.base64EncodedString()]); self.stq(peer) { $0.sendError = nil } }
            catch { let m = error.localizedDescription; self.stq(peer) { $0.sendError = m } }
        }
    }

    private func run(_ peer: Int, _ tok: NIDiscoveryToken) {
        guard let s = sessions[peer] else { return }
        let cfg = NINearbyPeerConfiguration(peerToken: tok)
        if #available(iOS 16.0, *), UWBManager.supportsCamera, st[peer]?.camera == true, arSession != nil { cfg.isCameraAssistanceEnabled = true }
        s.run(cfg)
        st[peer, default: UWBPeerState()].running = true
    }

    /// 收到對方的 token（來自 sync 的 uwb_inbox）
    func receive(from peer: Int, kind: String, payload: String) {
        guard UWBManager.supported, kind == "ni_token" else { return }
        q.async { [weak self] in self?.receiveQ(peer, payload) }
    }
    private func receiveQ(_ peer: Int, _ payload: String) {
        guard let data = Data(base64Encoded: payload),
              let tok = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from: data) else { return }
        defer { publish() }
        let changed = peerToken[peer] != tok
        peerToken[peer] = tok
        st[peer, default: UWBPeerState()].tokenRecv = Date()
        let s = ensureSession(peer)
        if changed || st[peer]?.running != true { run(peer, tok) }
        // 對方先發起或對方重開過 App：回送我的 token
        if changed { sendToken(peer) }
        _ = s
    }

    // MARK: NISessionDelegate
    func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
        guard let peer = peerOf[ObjectIdentifier(session)], let o = nearbyObjects.first else { return }
        var r = rd[peer] ?? UWBReading(distance: nil, direction: nil, horizontalAngle: nil, world: nil, t: Date(), converged: false)
        r.distance = o.distance; r.direction = o.direction; r.t = Date()
        if #available(iOS 16.0, *) {
            r.horizontalAngle = o.horizontalAngle
            r.world = session.worldTransform(for: o)
        }
        rd[peer] = r
        st[peer]?.updates += 1
        if st[peer]?.updates == 1 { log("UWB 已與對方連線測距") }
        publish()
    }
    @available(iOS 16.0, *)
    func session(_ session: NISession, didUpdateAlgorithmConvergence convergence: NIAlgorithmConvergence, for object: NINearbyObject?) {
        publish()          // 30 ms 後發布（含下面的變更）
        guard let peer = peerOf[ObjectIdentifier(session)] else { return }
        switch convergence.status {
        case .converged: rd[peer]?.converged = true; st[peer]?.convergence = "已收斂"
        case .notConverged(let reasons):
            rd[peer]?.converged = false
            let m: [String] = reasons.map { r in
                switch r {
                case .insufficientMovement: return "請左右移動手機"
                case .insufficientHorizontalSweep: return "請水平掃動手機"
                case .insufficientVerticalSweep: return "請上下移動手機"
                case .insufficientLighting: return "光線不足"
                default: return "收斂中"
                }
            }
            st[peer]?.convergence = m.joined(separator: "、")
        case .unknown: st[peer]?.convergence = "未知"
        @unknown default: break
        }
    }
    func session(_ session: NISession, didRemove nearbyObjects: [NINearbyObject], reason: NINearbyObject.RemovalReason) {
        publish()          // 30 ms 後發布（含下面的變更）
        guard let peer = peerOf[ObjectIdentifier(session)] else { return }
        rd[peer] = nil; st[peer]?.running = false
        st[peer]?.lastError = reason == .timeout ? "訊號逾時（距離太遠或被遮擋）" : "對方結束連線"
        // 對方離開或暫停：重新交換 token
        st[peer]?.tokenSent = nil
        if reason == .peerEnded { peerToken[peer] = nil }
    }
    func sessionWasSuspended(_ session: NISession) {
        publish()          // 30 ms 後發布（含下面的變更）
        if let peer = peerOf[ObjectIdentifier(session)] { st[peer]?.lastError = "已暫停（App 不在前景）" }
    }
    func sessionSuspensionEnded(_ session: NISession) {
        publish()          // 30 ms 後發布（含下面的變更）
        guard let peer = peerOf[ObjectIdentifier(session)] else { return }
        if let tok = peerToken[peer] { run(peer, tok) }
    }
    func session(_ session: NISession, didInvalidateWith error: Error) {
        guard let peer = peerOf[ObjectIdentifier(session)] else { return }
        peerOf[ObjectIdentifier(session)] = nil; sessions[peer] = nil; rd[peer] = nil
        var st = st[peer] ?? UWBPeerState()
        st.running = false; st.lastError = error.localizedDescription; st.tokenSent = nil
        if let e = error as? NIError {
            if e.code == .userDidNotAllow { denied = true; st.lastError = "未允許「附近互動」權限（設定 → 黃金瞳 → 附近互動）" }
            // 相機輔助設定失敗：改用不含相機輔助的 UWB（仍有距離＋方向）
            if st.camera, e.code == .invalidConfiguration || e.code.rawValue == -5884 || e.code.rawValue == -5882 { st.camera = false; st.lastError = "相機輔助無法啟用，已改用一般 UWB" }
        }
        st[peer] = st
        publish()
        if !denied { q.asyncAfter(deadline: .now() + 1) { [weak self] in self?.ensureSession(peer); self?.sendToken(peer); self?.publish() } }
    }
    /// 在 q 上修改某位對方的狀態
    private func stqImpl(_ peer: Int, _ f: (inout UWBPeerState) -> Void) { if var x = st[peer] { f(&x); st[peer] = x; publish() } }
    private func stq(_ peer: Int, _ f: @escaping (inout UWBPeerState) -> Void) { q.async { [weak self] in self?.stqImpl(peer, f) } }
    func stopAll() {
        q.async { [weak self] in
            guard let self else { return }
            self.sessions.values.forEach { $0.invalidate() }; self.sessions = [:]; self.peerOf = [:]; self.rd = [:]; self.st = [:]; self.peerToken = [:]
            self.publish()
        }
    }
    var activeCount: Int { readings.values.filter { Date().timeIntervalSince($0.t) < 2 }.count }

    /// 診斷用文字
    func describe(_ peer: Int) -> (ok: Bool?, text: String) {
        guard UWBManager.supported else { return (nil, "這支手機沒有 UWB") }
        if permissionDenied { return (false, "未允許「附近互動」權限") }
        guard let st = state[peer] else { return (nil, "尚未建立（需對方也是 iPhone 11 以上並開著黃金瞳）") }
        if let r = readings[peer], Date().timeIntervalSince(r.t) < 2 {
            var s = String(format: "測距中 %.2fm", r.distance ?? -1)
            s += r.world != nil ? " · 3D 位置" : r.direction != nil ? " · 有方向" : " · 只有距離"
            if !st.convergence.isEmpty, r.world == nil { s += "（\(st.convergence)）" }
            return (true, s)
        }
        var parts: [String] = []
        parts.append(st.tokenSent != nil ? "已送出金鑰" : "金鑰未送出")
        parts.append(st.tokenRecv != nil ? "已收到對方金鑰" : "尚未收到對方金鑰（對方 App 需開在雷達畫面）")
        if let e = st.sendError { parts.append("傳送失敗：\(e)") }
        if let e = st.lastError { parts.append(e) }
        return (false, parts.joined(separator: " · "))
    }
}
