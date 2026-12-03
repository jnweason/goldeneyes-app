// 黃金瞳 iOS：氣泡元件、網頁面板、緊急求救服務、App 進入點
import UIKit
import WebKit
import CoreLocation

// MARK: - 浮動標籤（圓點＋名稱＋訊息）
// 好友：黃色閃爍圓點；非好友、店家：蒂芬妮綠；求救：紅色快閃
final class BubbleView: UIView {
    var onTap: ((Entity) -> Void)?
    private var entity: Entity?
    private let dot = UIView(), title = UILabel(), msg = UILabel(), dbg = UILabel()
    private var key = ""
    private var cachedSize = CGSize.zero
    static let tiffany = UIColor(red: 0.04, green: 0.73, blue: 0.71, alpha: 1)
    static let friendYellow = UIColor(red: 1.0, green: 0.83, blue: 0.0, alpha: 1)
    static let sosRed = UIColor(red: 1.0, green: 0.23, blue: 0.19, alpha: 1)
    var showDebug = false

    static func color(_ kind: String) -> UIColor {
        switch kind {
        case "vehicle": return UIColor(red: 0.12, green: 0.64, blue: 0.64, alpha: 1)
        case "merchant": return UIColor(red: 0.88, green: 0.40, blue: 0.31, alpha: 1)
        case "device": return UIColor(red: 0.36, green: 0.49, blue: 0.98, alpha: 1)
        case "building": return UIColor(red: 0.55, green: 0.36, blue: 0.96, alpha: 1)
        case "sos": return sosRed
        default: return UIColor(red: 0.79, green: 0.59, blue: 0.11, alpha: 1)
        }
    }
    static func dotColor(_ e: Entity) -> UIColor { e.kind == "sos" ? sosRed : (e.isFriend ? friendYellow : tiffany) }

    private static func shadow(_ l: UILabel) {
        l.layer.shadowColor = UIColor.black.cgColor; l.layer.shadowOpacity = 0.95; l.layer.shadowRadius = 2.5
        l.layer.shadowOffset = CGSize(width: 0, height: 1); l.layer.masksToBounds = false
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        dot.layer.cornerRadius = 5.5; dot.layer.borderWidth = 1.5; dot.layer.borderColor = UIColor(white: 1, alpha: 0.45).cgColor
        dot.layer.shadowOpacity = 0.9; dot.layer.shadowRadius = 4; dot.layer.shadowOffset = .zero
        title.font = .systemFont(ofSize: 19, weight: .heavy); title.textColor = .white
        msg.font = .systemFont(ofSize: 14, weight: .semibold); msg.textColor = .white; msg.textAlignment = .center
        dbg.font = .monospacedSystemFont(ofSize: 10, weight: .semibold); dbg.textColor = UIColor(red: 0.6, green: 1, blue: 0.7, alpha: 1); dbg.textAlignment = .center
        [title, msg, dbg].forEach { BubbleView.shadow($0); addSubview($0) }
        addSubview(dot)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        isAccessibilityElement = true; accessibilityTraits = .button
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func tap() { if let e = entity { onTap?(e) } }

    /// 回傳標籤大小
    @discardableResult
    func configure(entity e: Entity, method: PlaceMethod, distance: Double, lod: Int) -> CGSize {
        entity = e
        let m = e.bubbleMessage
        let k = "\(e.id)|\(e.name)|\(m)|\(e.isFriend)|\(showDebug ? method.rawValue + String(format: "%.0f", distance.isFinite ? distance : -1) : "")"
        if k == key, cachedSize != .zero {
            updateBlink(e); return cachedSize
        }
        if k != key {
            key = k
            let c = BubbleView.dotColor(e)
            dot.backgroundColor = c; dot.layer.shadowColor = c.cgColor
            title.text = String(e.name.prefix(16))
            msg.text = m.isEmpty ? nil : "<\(m.prefix(28))>"
            dbg.text = showDebug ? "\(method.rawValue) · \(distance.isFinite ? String(format: "%.1f", distance) : "?")m" : nil
            accessibilityLabel = "\(e.name)，\(m)" + (distance.isFinite && distance < 1e6 ? "，約 \(Int(distance.rounded())) 公尺" : "")
            setNeedsLayout()
        }
        updateBlink(e)
        cachedSize = measure()
        return cachedSize
    }
    private func updateBlink(_ e: Entity) {
        // 閃爍（離開畫面或回到前景後動畫可能被移除，每次確認）
        let blink = e.isFriend || e.kind == "sos"
        if blink && dot.layer.animation(forKey: "blink") == nil {
            let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = 1; a.toValue = 0.2
            a.duration = e.kind == "sos" ? 0.3 : 0.55; a.autoreverses = true; a.repeatCount = .infinity
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut); a.isRemovedOnCompletion = false
            dot.layer.add(a, forKey: "blink")
        } else if !blink { dot.layer.removeAnimation(forKey: "blink") }
    }
    private func measure() -> CGSize {
        let t = title.sizeThatFits(CGSize(width: 400, height: 40)), mm = msg.text == nil ? .zero : msg.sizeThatFits(CGSize(width: 280, height: 30))
        let d = dbg.text == nil ? .zero : dbg.sizeThatFits(CGSize(width: 280, height: 20))
        let w = max(t.width + 18, min(mm.width, 280), d.width) + 12
        return CGSize(width: w, height: t.height + (mm.height > 0 ? mm.height + 1 : 0) + (d.height > 0 ? d.height : 0) + 8)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let t = title.sizeThatFits(CGSize(width: 400, height: 40))
        let rowW = t.width + 18
        let x0 = (bounds.width - rowW) / 2
        dot.frame = CGRect(x: x0, y: 4 + (t.height - 11) / 2, width: 11, height: 11)
        title.frame = CGRect(x: x0 + 18, y: 4, width: t.width, height: t.height)
        var y = 4 + t.height + 1
        if msg.text != nil { let h = msg.sizeThatFits(CGSize(width: 280, height: 30)).height; msg.frame = CGRect(x: 0, y: y, width: bounds.width, height: h); y += h }
        else { msg.frame = .zero }
        dbg.frame = dbg.text == nil ? .zero : CGRect(x: 0, y: y, width: bounds.width, height: 14)
    }
}

// MARK: - SOS 按鈕：觸碰立即擴散波紋，連續按住 3 秒啟動
final class SOSHoldButton: UIView {
    var onFire: (() -> Void)?
    var onTap: (() -> Void)?
    var holdSeconds: Double = 3
    private let label = UILabel()
    private let ring = CAShapeLayer(), track = CAShapeLayer()
    private var start: CFTimeInterval = 0
    private var link: CADisplayLink?
    private var ripple: Timer?
    private let light = UIImpactFeedbackGenerator(style: .medium)
    private let heavy = UINotificationFeedbackGenerator()
    private var lastTick = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.9, green: 0.22, blue: 0.21, alpha: 1)
        layer.borderColor = UIColor.white.cgColor; layer.borderWidth = 3
        layer.shadowColor = UIColor.black.cgColor; layer.shadowOpacity = 0.4; layer.shadowRadius = 8; layer.shadowOffset = CGSize(width: 0, height: 4)
        label.text = "SOS"; label.font = .systemFont(ofSize: 19, weight: .black); label.textColor = .white; label.textAlignment = .center
        addSubview(label)
        [track, ring].forEach { l in l.fillColor = UIColor.clear.cgColor; l.lineWidth = 5; l.lineCap = .round; layer.addSublayer(l) }
        track.strokeColor = UIColor(white: 1, alpha: 0.25).cgColor
        ring.strokeColor = UIColor.white.cgColor; ring.strokeEnd = 0
        isMultipleTouchEnabled = false; isExclusiveTouch = true
        isAccessibilityElement = true; accessibilityLabel = "緊急求救，按住三秒"; accessibilityTraits = .button
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.width / 2; label.frame = bounds
        let p = UIBezierPath(arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: bounds.width / 2 - 6, startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true)
        ring.path = p.cgPath; track.path = p.cgPath
    }
    // 擴大可點範圍（手指容易按到）
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { bounds.insetBy(dx: -14, dy: -14).contains(point) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        start = CACurrentMediaTime(); lastTick = 0
        light.prepare(); heavy.prepare(); light.impactOccurred()
        UIView.animate(withDuration: 0.12) { self.transform = CGAffineTransform(scaleX: 1.12, y: 1.12) }
        spawnRipple()
        ripple?.invalidate()
        ripple = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: true) { [weak self] _ in self?.spawnRipple() }
        link?.invalidate()
        link = CADisplayLink(target: self, selector: #selector(step)); link?.add(to: .main, forMode: .common)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(fired: false, tapped: CACurrentMediaTime() - start < holdSeconds) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(fired: false, tapped: false) }

    @objc private func step() {
        let p = min(1, (CACurrentMediaTime() - start) / holdSeconds)
        CATransaction.begin(); CATransaction.setDisableActions(true); ring.strokeEnd = CGFloat(p); CATransaction.commit()
        let sec = Int(p * holdSeconds)
        if sec > lastTick, p < 1 { lastTick = sec; light.impactOccurred(intensity: 0.6 + 0.2 * CGFloat(sec)) }
        label.text = p < 1 ? "\(max(1, Int(ceil(holdSeconds * (1 - p)))))" : "SOS"
        if p >= 1 { heavy.notificationOccurred(.warning); finish(fired: true, tapped: false); onFire?() }
    }
    private func finish(fired: Bool, tapped: Bool) {
        guard link != nil else { return }
        link?.invalidate(); link = nil; ripple?.invalidate(); ripple = nil
        UIView.animate(withDuration: 0.15) { self.transform = .identity }
        ring.strokeEnd = 0; label.text = "SOS"
        if !fired && tapped { onTap?() }
    }
    private func spawnRipple() {
        guard let sup = superview else { return }
        let r = CAShapeLayer()
        let d = bounds.width
        r.frame = CGRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)
        r.path = UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: d, height: d)).cgPath
        r.fillColor = UIColor(red: 1, green: 0.3, blue: 0.25, alpha: 0.25).cgColor
        r.strokeColor = UIColor(red: 1, green: 0.35, blue: 0.3, alpha: 0.9).cgColor; r.lineWidth = 3
        sup.layer.insertSublayer(r, below: layer)
        let g = CAAnimationGroup()
        let s = CABasicAnimation(keyPath: "transform.scale"); s.fromValue = 1; s.toValue = 3.0
        let o = CABasicAnimation(keyPath: "opacity"); o.fromValue = 0.9; o.toValue = 0
        g.animations = [s, o]; g.duration = 1.0; g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        g.isRemovedOnCompletion = false; g.fillMode = .forwards
        r.add(g, forKey: "rip")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) { r.removeFromSuperlayer() }
    }
}

// MARK: - 網頁面板（訊息、店家、我的、SOS…沿用網頁介面）
final class WebPanelController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private let panel: String, data: [String: Any], loc: CLLocation?, heading: Double?
    private var web: WKWebView!
    var onSOS: ((Bool, [String: Any]) -> Void)?
    var onLogin: ((String) -> Void)?
    var onRefresh: (() -> Void)?
    var onShowNearby: ((Bool) -> Void)?
    var showNearbyState = false
    private var shared: Bool { panel != "auth" }
    private let nearSwitch = UISwitch()

    init(panel: String, data: [String: Any] = [:], location: CLLocation? = nil, heading: Double? = nil) {
        self.panel = panel; self.data = data; self.loc = location; self.heading = heading
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1)
        if shared {
            // 共用預載的網頁：不必每次重新下載，點按後立即開啟
            let pw = PanelWeb.shared
            pw.host = self
            web = pw.web
            var top: CGFloat = 0
            if panel == "me" {
                // 原生開關：不受網站版本影響，一定看得到
                let bar = UIView(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 150))
                bar.autoresizingMask = [.flexibleWidth]
                bar.backgroundColor = UIColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1)
                func row(_ title: String, _ sub: String, _ sw: UISwitch, y: CGFloat) {
                    let t = UILabel(frame: CGRect(x: 18, y: y + 12, width: bar.bounds.width - 100, height: 22)); t.text = title
                    t.font = .systemFont(ofSize: 17, weight: .bold); t.textColor = UIColor(white: 0.1, alpha: 1); t.autoresizingMask = [.flexibleWidth]
                    let s = UILabel(frame: CGRect(x: 18, y: y + 35, width: bar.bounds.width - 100, height: 34)); s.text = sub
                    s.font = .systemFont(ofSize: 12); s.textColor = UIColor(white: 0.4, alpha: 1); s.numberOfLines = 2; s.autoresizingMask = [.flexibleWidth]
                    sw.onTintColor = UIColor(red: 0.79, green: 0.59, blue: 0.11, alpha: 1)
                    sw.frame.origin = CGPoint(x: bar.bounds.width - 18 - 51, y: y + 22); sw.autoresizingMask = [.flexibleLeftMargin]
                    [t, s, sw].forEach { bar.addSubview($0) }
                }
                nearSwitch.isOn = showNearbyState
                nearSwitch.addAction(UIAction { [weak self] _ in guard let me = self else { return }; me.onShowNearby?(me.nearSwitch.isOn) }, for: .valueChanged)
                row("顯示附近", "附近清單、側邊提示、店家與大樓（人與車一律顯示）", nearSwitch, y: 0)
                let bgSwitch = UISwitch(); bgSwitch.isOn = Config.bgAllowed
                bgSwitch.addAction(UIAction { [weak bgSwitch] _ in Config.bgAllowed = bgSwitch?.isOn ?? true }, for: .valueChanged)
                row("背景執行", "螢幕關閉、手機放口袋或使用其他 App 時，仍讓附近的人準確辨識你（使用聲波測距與定位，較耗電）", bgSwitch, y: 74)
                let line = UIView(frame: CGRect(x: 0, y: 149, width: bar.bounds.width, height: 1)); line.backgroundColor = UIColor(white: 0.85, alpha: 1); line.autoresizingMask = [.flexibleWidth]
                bar.addSubview(line)
                view.addSubview(bar); top = 150
            }
            web.frame = CGRect(x: 0, y: top, width: view.bounds.width, height: view.bounds.height - top)
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(web)
            pw.open(panel: panel, data: data, loc: loc)
            return
        }
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let ucc = WKUserContentController(); ucc.add(WeakHandler(self), name: "ge"); cfg.userContentController = ucc
        web = WKWebView(frame: view.bounds, configuration: cfg)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.navigationDelegate = self; web.uiDelegate = self
        web.isOpaque = false; web.backgroundColor = view.backgroundColor
        view.addSubview(web)
        var frag = "p=\(panel)"
        if let t = Config.token, panel != "auth" { frag += "&t=\(t)" }
        if let l = loc { frag += "&pos=\(l.coordinate.latitude),\(l.coordinate.longitude),\(Int(l.horizontalAccuracy)),\(l.altitude),\(Int(max(0, l.verticalAccuracy)))" }
        if !data.isEmpty, let j = try? JSONSerialization.data(withJSONObject: data), let s = String(data: j, encoding: .utf8) {
            frag += "&d=" + (s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        }
        if let url = URL(string: Config.server + "index.html?embed=1&native=ios&appv=" + Config.version + "#" + frag) { web.load(URLRequest(url: url)) }
        isModalInPresentation = panel == "auth"
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if shared, PanelWeb.shared.host === self { PanelWeb.shared.hide() }
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any] else { return }
        handle(m)
    }
    func handle(_ m: [String: Any]) {
        guard let type = m["type"] as? String else { return }
        switch type {
        case "close": dismiss(animated: true)
        case "login":
            if let t = m["token"] as? String { Config.token = t; onLogin?(t) }
        case "logout": dismiss(animated: false) { (UIApplication.shared.delegate as? AppDelegate)?.logout() }
        case "sos": onSOS?((m["active"] as? Bool) ?? false, [:])
        case "sos_details": if let d = m["details"] as? [String: Any] { SOSService.shared.details = d }
        case "friend", "refresh": onRefresh?()
        case "show_nearby": let on = (m["on"] as? Bool) ?? false; nearSwitch.setOn(on, animated: true); onShowNearby?(on)
        default: break
        }
    }
    // tel: / sms: / 外部連結交給系統開啟
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let u = a.request.url, let s = u.scheme, !["http", "https", "about", "data", "blob"].contains(s) {
            UIApplication.shared.open(u); decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures f: WKWindowFeatures) -> WKWebView? {
        if let u = a.request.url { UIApplication.shared.open(u) }
        return nil
    }
    func webView(_ w: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }
}
/// 預載、共用的面板網頁：App 啟動時載入一次，之後每個按鈕只呼叫 GE_open（毫秒級）
final class PanelWeb: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    static let shared = PanelWeb()
    let web: WKWebView
    weak var host: WebPanelController?
    private(set) var ready = false
    private var loadedKey = ""
    private var pending: String?
    private var loading = false

    override init() {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.websiteDataStore = .default()
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: cfg)
        super.init()
        cfg.userContentController.add(WeakHandler(self), name: "ge")
        web.navigationDelegate = self; web.uiDelegate = self
        web.isOpaque = false; web.backgroundColor = UIColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1)
        web.scrollView.contentInsetAdjustmentBehavior = .never
    }
    /// 啟動或登入後呼叫：在背景先把網頁載好
    private var version = ""
    /// version：伺服器回報的網站版本；網站更新後自動重新載入最新網頁
    func prepare(version v: String? = nil) {
        guard let t = Config.token else { return }
        if let v, !v.isEmpty { version = v }
        let key = Config.server + "|" + t + "|" + version
        if key == loadedKey && (ready || loading) { return }
        loadedKey = key; ready = false; loading = true
        let bust = version.isEmpty ? String(Int(Date().timeIntervalSince1970)) : version
        if let url = URL(string: Config.server + "index.html?embed=1&native=ios&appv=" + Config.version + "&v=" + bust + "#p=none&t=" + t) {
            // 主網頁不使用手機暫存（避免載到舊版），程式與圖檔仍走快取
            web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
        }
    }
    func reset() { loadedKey = ""; ready = false; loading = false; pending = nil; web.loadHTMLString("", baseURL: nil) }

    private func js(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(["v": v]), let d = try? JSONSerialization.data(withJSONObject: ["v": v]), let s = String(data: d, encoding: .utf8) else { return "null" }
        return "(" + s + ").v"
    }
    func open(panel: String, data: [String: Any], loc: CLLocation?) {
        var code = ""
        if let l = loc { code += "GE_setPos(\(l.coordinate.latitude),\(l.coordinate.longitude),\(Int(l.horizontalAccuracy)),\(l.altitude),\(Int(max(0, l.verticalAccuracy))));" }
        code += "GE_open(\(js(panel)),\(js(data)));"
        if ready { web.evaluateJavaScript(code, completionHandler: nil) }
        else { pending = code; if !loading { loadedKey = ""; prepare() } }
    }
    func hide() { if ready { web.evaluateJavaScript("window.GE_hide && GE_hide()", completionHandler: nil) } }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any] else { return }
        if (m["type"] as? String) == "ready" {
            ready = true; loading = false
            if let p = pending { pending = nil; web.evaluateJavaScript(p, completionHandler: nil) }
            return
        }
        host?.handle(m)
    }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { loading = false; loadedKey = "" }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { loading = false; loadedKey = "" }
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { ready = false; loading = false; loadedKey = ""; prepare() }
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let u = a.request.url, let s = u.scheme, !["http", "https", "about", "data", "blob"].contains(s) {
            UIApplication.shared.open(u); decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures f: WKWindowFeatures) -> WKWebView? {
        if let u = a.request.url { UIApplication.shared.open(u) }
        return nil
    }
    func webView(_ w: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }
}

/// 避免 WKUserContentController 強參考造成記憶體洩漏
final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { target?.userContentController(c, didReceive: m) }
}

// MARK: - 緊急求救（原生：背景定位持續回報＋藍牙 SOS 信標）
final class SOSService {
    static let shared = SOSService()
    private(set) var active: Bool = UserDefaults.standard.bool(forKey: "ge.sos")
    var details: [String: Any] = ["people": 1, "injured": 0, "trapped": 0, "note": ""]
    private weak var location: LocationService?
    private weak var ble: BLEService?
    private var timer: Timer?

    func attach(location: LocationService, ble: BLEService) {
        self.location = location; self.ble = ble
        if active { location.setBackground(true); schedule() }
    }
    func start(details: [String: Any], eid: UInt32) {
        if !details.isEmpty { self.details = details }
        active = true; UserDefaults.standard.set(true, forKey: "ge.sos")
        location?.setBackground(true)
        if eid != 0 { ble?.setEid(eid, sos: true) }
        schedule(); beat()
    }
    func stop(eid: UInt32) {
        active = false; UserDefaults.standard.set(false, forKey: "ge.sos")
        timer?.invalidate(); timer = nil
        location?.setBackground(false)
        ble?.setEid(eid, sos: false)
    }
    private func schedule() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.beat() }
    }
    /// 心跳：即使 App 在背景（背景定位模式）也會持續送出位置
    private func beat() {
        guard active, let l = location?.location else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let lv = UIDevice.current.batteryLevel
        var b: [String: Any] = ["lat": l.coordinate.latitude, "lon": l.coordinate.longitude, "acc": Int(l.horizontalAccuracy)]
        if l.verticalAccuracy > 0 { b["alt"] = l.altitude; b["alt_acc"] = l.verticalAccuracy }
        if lv >= 0 { b["battery"] = Int(lv * 100) }
        for (k, v) in details { b[k] = v }
        Task { _ = try? await API.shared.call("sos_start", b) }
    }
}

// MARK: - App 進入點
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ app: UIApplication, didFinishLaunchingWithOptions opts: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        CrashLog.install()
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.overrideUserInterfaceStyle = .dark
        showRoot()
        // 上次閃退：顯示原因並送回伺服器，方便修正
        if let log = CrashLog.take() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                let a = UIAlertController(title: "上次 App 意外關閉", message: "請按「複製紀錄」，把內容貼給開發者以便修正。\n\n" + String(log.prefix(400)), preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "複製紀錄", style: .default) { _ in UIPasteboard.general.string = log })
                a.addAction(UIAlertAction(title: "好", style: .cancel))
                self?.window?.rootViewController?.topmost.present(a, animated: true)
            }
        }
        window?.makeKeyAndVisible()
        return true
    }
    func showRoot() {
        if Config.token != nil { window?.rootViewController = RadarViewController() }
        else {
            let host = UIViewController(); host.view.backgroundColor = .black
            window?.rootViewController = host
            DispatchQueue.main.async {
                let auth = WebPanelController(panel: "auth")
                auth.modalPresentationStyle = .fullScreen
                auth.onLogin = { [weak self] _ in self?.window?.rootViewController?.dismiss(animated: true) { self?.showRoot() } }
                host.present(auth, animated: false)
            }
        }
    }
    func logout() {
        Config.token = nil
        PanelWeb.shared.reset()
        window?.rootViewController?.dismiss(animated: false)
        showRoot()
    }
}


// MARK: - 閃退紀錄（下次開啟時顯示並回報）
enum CrashLog {
    static var path: String { NSTemporaryDirectory() + "ge-crash.txt" }
    static var header = ""
    static func install() {
        header = "黃金瞳 \(Config.version) · iOS \(UIDevice.current.systemVersion) · \(UIDevice.current.model)"
        _ = path
        NSSetUncaughtExceptionHandler { e in
            CrashLog.write("例外：\(e.name.rawValue) \(e.reason ?? "")\n" + e.callStackSymbols.prefix(40).joined(separator: "\n"))
        }
        for s in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(s) { sig in
                CrashLog.write("訊號 \(sig)\n" + Thread.callStackSymbols.prefix(40).joined(separator: "\n"))
                signal(sig, SIG_DFL); raise(sig)
            }
        }
    }
    static func write(_ s: String) {
        let text = header + " · \(Date())\n" + s
        try? text.write(toFile: path, atomically: false, encoding: .utf8)
    }
    static func take() -> String? {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(atPath: path)
        return s
    }
}

extension UIViewController {
    var topmost: UIViewController { presentedViewController?.topmost ?? self }
}
