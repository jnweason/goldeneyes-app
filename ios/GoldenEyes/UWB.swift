// 黃金瞳 iOS：UWB 精準測距測向（NearbyInteraction ＋ ARKit 相機輔助）
// 每位對方建立一個 NISession，透過伺服器交換 discovery token；
// 開啟相機輔助（iOS 16+）後，系統直接給出對方在 AR 世界中的 3D 位置，氣泡可精準放在對方身上。
import Foundation
import NearbyInteraction
import ARKit
import simd

struct UWBReading {
    var distance: Float?
    var direction: simd_float3?          // 裝置座標：x 右、y 上、z 指向使用者（螢幕外）
    var world: simd_float4x4?            // 相機輔助：對方在 AR 世界中的位置
    var t: Date
    var converged: Bool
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

    weak var arSession: ARSession?
    private var sessions: [Int: NISession] = [:]       // 對方 user id → session
    private var peerOf: [ObjectIdentifier: Int] = [:]
    private var sentAt: [Int: Date] = [:]
    private var running: Set<Int> = []
    private(set) var readings: [Int: UWBReading] = [:]
    var maxPeers = 6
    var onLog: ((String) -> Void)?

    // MARK: 依附近名單維護 session（只對有 UWB 的 iPhone 建立）
    func maintain(candidates: [Entity], myDistance: (Entity) -> Double) {
        guard UWBManager.supported else { return }
        let want = candidates
            .filter { $0.uwb && $0.platform == "ios" && $0.movable && myDistance($0) < 60 }
            .sorted { myDistance($0) < myDistance($1) }
            .prefix(maxPeers).map { $0.ref }
        // 移除不需要的
        for (peer, s) in sessions where !want.contains(peer) {
            s.invalidate(); sessions[peer] = nil; running.remove(peer); readings[peer] = nil
        }
        // 對新的對象建立 session 並送出我的 token
        for peer in want where sessions[peer] == nil { _ = ensureSession(peer); sendToken(peer) }
        // 尚未連上的，每 6 秒重送一次 token（對方可能剛上線）
        for peer in want where !running.contains(peer) {
            if let t = sentAt[peer], Date().timeIntervalSince(t) < 6 { continue }
            sendToken(peer)
        }
    }

    private func ensureSession(_ peer: Int) -> NISession {
        if let s = sessions[peer] { return s }
        let s = NISession()
        s.delegate = self
        if #available(iOS 16.0, *), UWBManager.supportsCamera, let ar = arSession { s.setARSession(ar) }
        sessions[peer] = s; peerOf[ObjectIdentifier(s)] = peer
        return s
    }

    private func sendToken(_ peer: Int) {
        guard let s = sessions[peer], let tok = s.discoveryToken,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: tok, requiringSecureCoding: true) else { return }
        sentAt[peer] = Date()
        Task { try? await API.shared.call("uwb_send", ["to": peer, "kind": "ni_token", "payload": data.base64EncodedString()]) }
    }

    /// 收到對方的 token（來自 sync 的 uwb_inbox）
    func receive(from peer: Int, kind: String, payload: String) {
        guard UWBManager.supported, kind == "ni_token", let data = Data(base64Encoded: payload),
              let tok = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from: data) else { return }
        let isNew = sessions[peer] == nil
        let s = ensureSession(peer)
        let cfg = NINearbyPeerConfiguration(peerToken: tok)
        if #available(iOS 16.0, *), UWBManager.supportsCamera, arSession != nil { cfg.isCameraAssistanceEnabled = true }
        s.run(cfg)
        running.insert(peer)
        if isNew || sentAt[peer] == nil { sendToken(peer) }      // 對方先發起：回送我的 token
        onLog?("UWB 已與 #\(peer) 建立測距")
    }

    // MARK: NISessionDelegate
    func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
        guard let peer = peerOf[ObjectIdentifier(session)], let o = nearbyObjects.first else { return }
        var r = readings[peer] ?? UWBReading(distance: nil, direction: nil, world: nil, t: Date(), converged: false)
        r.distance = o.distance; r.direction = o.direction; r.t = Date()
        if #available(iOS 16.0, *) { r.world = session.worldTransform(for: o) }
        readings[peer] = r
    }
    @available(iOS 16.0, *)
    func session(_ session: NISession, didUpdateAlgorithmConvergence convergence: NIAlgorithmConvergence, for object: NINearbyObject?) {
        guard let peer = peerOf[ObjectIdentifier(session)] else { return }
        if case .converged = convergence.status { readings[peer]?.converged = true } else { readings[peer]?.converged = false }
    }
    func session(_ session: NISession, didRemove nearbyObjects: [NINearbyObject], reason: NINearbyObject.RemovalReason) {
        guard let peer = peerOf[ObjectIdentifier(session)] else { return }
        readings[peer] = nil; running.remove(peer)
        if reason == .timeout { sentAt[peer] = nil }     // 對方離開或暫停：之後重新交換 token
    }
    func sessionWasSuspended(_ session: NISession) {}
    func sessionSuspensionEnded(_ session: NISession) {
        if let peer = peerOf[ObjectIdentifier(session)] { running.remove(peer); sentAt[peer] = nil }
    }
    func session(_ session: NISession, didInvalidateWith error: Error) {
        guard let peer = peerOf[ObjectIdentifier(session)] else { return }
        sessions[peer] = nil; peerOf[ObjectIdentifier(session)] = nil; running.remove(peer); readings[peer] = nil; sentAt[peer] = nil
        onLog?("UWB #\(peer) 中斷：\(error.localizedDescription)")
    }
    func stopAll() { sessions.values.forEach { $0.invalidate() }; sessions = [:]; peerOf = [:]; running = []; readings = [:] }
    var activeCount: Int { readings.values.filter { Date().timeIntervalSince($0.t) < 2 }.count }
}
