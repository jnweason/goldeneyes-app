// 黃金瞳 iOS：即時推播（WebSocket）
// 伺服器只送「叫醒」訊號，App 收到後立刻同步；伺服器沒有推播功能時（共享主機）自動改回定時同步
import Foundation

final class PushClient: NSObject {
    var onPoke: (([String]) -> Void)?
    private(set) var connected = false
    private(set) var unavailable = false
    private var task: URLSessionWebSocketTask?
    private lazy var session = URLSession(configuration: .default)
    private var backoff = 1.0
    private var stopped = true
    private var expiresAt = Date.distantPast
    private var connecting = false

    func start() { stopped = false; connect() }
    func stop() {
        stopped = true; connected = false
        task?.cancel(with: .goingAway, reason: nil); task = nil
    }

    private func connect() {
        guard !stopped, task == nil, !connecting else { return }
        connecting = true
        Task { @MainActor in
            defer { self.connecting = false }
            do {
                let r = try await API.shared.call("ws_ticket")
                guard let d = r as? [String: Any], let u = d["url"] as? String, let t = d["ticket"] as? String,
                      let url = URL(string: u + "?ticket=" + t) else {
                    // 伺服器沒有推播（例如共享主機）：5 分鐘後再確認一次
                    self.unavailable = true; self.retry(after: 300); return
                }
                self.unavailable = false
                let ws = self.session.webSocketTask(with: url)
                self.task = ws
                self.expiresAt = Date().addingTimeInterval(TimeInterval((d["ttl"] as? NSNumber)?.intValue ?? 3600) - 120)
                ws.resume()
                self.receive(ws)
            } catch { self.retry(after: self.backoff); self.backoff = min(30, self.backoff * 2) }
        }
    }
    private func retry(after s: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in self?.connect() }
    }
    private func receive(_ ws: URLSessionWebSocketTask) {
        ws.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, ws === self.task else { return }
                switch result {
                case .success(let m):
                    self.connected = true; self.backoff = 1
                    if case .string(let s) = m, let data = s.data(using: .utf8),
                       let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], (j["t"] as? String) == "poke" {
                        self.onPoke?(j["why"] as? [String] ?? [])
                    }
                    if Date() > self.expiresAt {        // 票證快到期：換新連線
                        ws.cancel(with: .goingAway, reason: nil); self.task = nil; self.connected = false; self.connect()
                    } else { self.receive(ws) }
                case .failure:
                    self.task = nil; self.connected = false
                    self.retry(after: self.backoff); self.backoff = min(30, self.backoff * 2)
                }
            }
        }
    }
}
