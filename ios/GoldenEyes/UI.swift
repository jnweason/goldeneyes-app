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
    private let loadingView = UIView(), spinner = UIActivityIndicatorView(style: .medium), loadingLbl = UILabel(), retryBtn = UIButton(type: .system)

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
            web.removeFromSuperview()
            web.frame = CGRect(x: 0, y: top, width: view.bounds.width, height: view.bounds.height - top)
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(web)
            // 載入中提示：網頁還沒準備好時顯示，絕不讓使用者看到一片空白
            loadingView.frame = web.frame; loadingView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            loadingView.backgroundColor = view.backgroundColor
            spinner.startAnimating(); spinner.translatesAutoresizingMaskIntoConstraints = false
            loadingLbl.text = "載入中…"; loadingLbl.font = .systemFont(ofSize: 15); loadingLbl.textColor = UIColor(white: 0.35, alpha: 1)
            loadingLbl.textAlignment = .center; loadingLbl.numberOfLines = 0; loadingLbl.translatesAutoresizingMaskIntoConstraints = false
            retryBtn.setTitle("重試", for: .normal); retryBtn.titleLabel?.font = .systemFont(ofSize: 16, weight: .bold); retryBtn.isHidden = true
            retryBtn.translatesAutoresizingMaskIntoConstraints = false
            retryBtn.addAction(UIAction { [weak self] _ in self?.retryBtn.isHidden = true; self?.loadingLbl.text = "載入中…"; PanelWeb.shared.retry() }, for: .touchUpInside)
            [spinner, loadingLbl, retryBtn].forEach { loadingView.addSubview($0) }
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: loadingView.centerXAnchor), spinner.topAnchor.constraint(equalTo: loadingView.topAnchor, constant: 120),
                loadingLbl.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 12), loadingLbl.leadingAnchor.constraint(equalTo: loadingView.leadingAnchor, constant: 24), loadingLbl.trailingAnchor.constraint(equalTo: loadingView.trailingAnchor, constant: -24),
                retryBtn.topAnchor.constraint(equalTo: loadingLbl.bottomAnchor, constant: 12), retryBtn.centerXAnchor.constraint(equalTo: loadingView.centerXAnchor),
            ])
            view.addSubview(loadingView)
            loadingView.isHidden = pw.ready
            pw.onReady = { [weak self] in self?.loadingView.isHidden = true }
            pw.onState = { [weak self] msg in
                guard let self else { return }
                self.loadingView.isHidden = false; self.loadingLbl.text = msg
                self.retryBtn.isHidden = !msg.contains("重試")
            }
            // 4 秒還沒好：顯示重試按鈕
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, !self.loadingView.isHidden else { return }
                self.loadingLbl.text = "網路較慢，仍在載入…"; self.retryBtn.isHidden = false
            }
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
        if shared, PanelWeb.shared.host === self {
            PanelWeb.shared.hide()
            PanelWeb.shared.onReady = nil; PanelWeb.shared.onState = nil
            PanelWeb.shared.host = nil
            PanelWeb.shared.park()            // 網頁放回雷達畫面底層，保持活著
        }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Perf.shared.panelOpened()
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
/// 預載、共用的面板網頁（v1.5.4 改為「手機內建面板套件」）
/// - 面板套件 panel.php（網頁＋樣式＋程式合成單一檔案）下載後存在手機，開面板直接讀手機裡的檔案，不必等網路
/// - 網站版本更新時在背景自動下載新套件，下次面板關閉時換上
/// - 網頁一直放在畫面階層裡（被相機畫面蓋住、使用者看不到），避免 iOS 把畫面外的網頁暫停而載入卡住
/// - 開面板前先確認網頁還活著；沒回應就立即用手機裡的套件重新載入（幾十毫秒）
final class PanelWeb: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    static let shared = PanelWeb()
    let web: WKWebView
    weak var host: WebPanelController?
    private(set) var ready = false
    private var pending: String?
    private var loading = false
    private var loadT: CFTimeInterval = 0
    private var loadedVersion = ""          // 目前網頁載入的套件版本
    private var serverVersion = ""
    private var downloading = false
    private var needReload = false
    private weak var parkView: UIView?
    var onReady: (() -> Void)?
    var onState: ((String) -> Void)?

    private static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("panel", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static var file: URL { dir.appendingPathComponent("panel.html") }
    private static var cachedVersion: String {
        get { UserDefaults.standard.string(forKey: "ge.panelVer") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "ge.panelVer") }
    }
    private static var cachedServer: String {
        get { UserDefaults.standard.string(forKey: "ge.panelSrv") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "ge.panelSrv") }
    }

    override init() {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.websiteDataStore = .default()
        web = WKWebView(frame: UIScreen.main.bounds, configuration: cfg)
        super.init()
        cfg.userContentController.add(WeakHandler(self), name: "ge")
        web.navigationDelegate = self; web.uiDelegate = self
        web.isOpaque = false; web.backgroundColor = UIColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1)
        web.scrollView.contentInsetAdjustmentBehavior = .never
    }

    /// 把網頁放回雷達畫面最底層（使用者看不到，但仍在畫面階層中，iOS 不會暫停它）
    func park(in v: UIView? = nil) {
        if let v { parkView = v }
        guard let pv = parkView, host == nil || host?.viewIfLoaded?.window == nil else { return }
        if web.superview !== pv {
            web.removeFromSuperview()
            web.frame = pv.bounds; web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            pv.insertSubview(web, at: 0)
        }
        if needReload { needReload = false; loadBundle() }
    }

    /// 啟動或每次同步後呼叫（version：伺服器網站版本）
    func prepare(version v: String? = nil) {
        guard Config.token != nil else { return }
        if let v, !v.isEmpty { serverVersion = v }
        // 1. 還沒載入：有手機內的套件就立即載入
        if !ready && !loading {
            if FileManager.default.fileExists(atPath: PanelWeb.file.path), PanelWeb.cachedServer == Config.server { loadBundle() }
            else { loadRemote() }
        }
        // 2. 伺服器版本與手機內套件不同 → 背景下載新套件
        if !serverVersion.isEmpty, serverVersion != PanelWeb.cachedVersion || PanelWeb.cachedServer != Config.server { download() }
    }

    private func bootScript() -> String {
        let boot: [String: Any] = ["appv": Config.version, "native": "ios", "hash": "p=none&t=" + (Config.token ?? "")]
        let j = (try? JSONSerialization.data(withJSONObject: boot)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "<script>window.GE_BOOT=" + j + ";</script>"
    }
    /// 從手機內的套件載入（不需網路下載網頁本身）
    private func loadBundle() {
        guard var html = try? String(contentsOf: PanelWeb.file, encoding: .utf8), let base = URL(string: Config.server) else { loadRemote(); return }
        if let r = html.range(of: "<head>") { html.insert(contentsOf: bootScript(), at: r.upperBound) } else { html = bootScript() + html }
        ready = false; loading = true; loadT = CACurrentMediaTime()
        loadedVersion = PanelWeb.cachedVersion
        Perf.shared.panelSource = "手機內建套件 \(loadedVersion)"
        web.loadHTMLString(html, baseURL: base)
        watchdog()
    }
    /// 第一次使用（手機內還沒有套件）：直接從伺服器載入
    private func loadRemote() {
        guard let t = Config.token, let url = URL(string: Config.server + "index.html?embed=1&native=ios&appv=" + Config.version + "&v=" + (serverVersion.isEmpty ? String(Int(Date().timeIntervalSince1970)) : serverVersion) + "#p=none&t=" + t) else { return }
        ready = false; loading = true; loadT = CACurrentMediaTime()
        Perf.shared.panelSource = "伺服器（手機內套件下載中）"
        web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6))
        watchdog()
    }
    /// 載入超過 6 秒沒完成：重新載入（不再等 20 秒）
    private func watchdog() {
        let t = loadT
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.loading, self.loadT == t else { return }
            self.loading = false
            self.onState?("面板載入逾時，重新載入中…")
            if FileManager.default.fileExists(atPath: PanelWeb.file.path) { self.loadBundle() } else { self.loadRemote() }
        }
    }
    private func download() {
        guard !downloading, let url = URL(string: Config.server + "panel.php?v=" + serverVersion) else { return }
        downloading = true
        let srv = Config.server
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue(Config.version, forHTTPHeaderField: "X-GE-App")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            let http = resp as? HTTPURLResponse
            let ver = http?.value(forHTTPHeaderField: "X-GE-Version") ?? ""
            let ok = http?.statusCode == 200 && !ver.isEmpty && (data?.count ?? 0) > 20_000 && String(data: data!.prefix(200), encoding: .utf8)?.contains("<") == true
            if ok, let data { try? data.write(to: PanelWeb.file, options: .atomic) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.downloading = false
                guard ok else { return }
                PanelWeb.cachedVersion = ver; PanelWeb.cachedServer = srv
                // 面板沒開著才換新版；開著就等關閉後（park）再換
                if self.host?.viewIfLoaded?.window != nil { self.needReload = true } else { self.loadBundle() }
            }
        }.resume()
    }
    func reset() { ready = false; loading = false; pending = nil; loadedVersion = ""; web.loadHTMLString("", baseURL: nil) }

    private func js(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(["v": v]), let d = try? JSONSerialization.data(withJSONObject: ["v": v]), let s = String(data: d, encoding: .utf8) else { return "null" }
        return "(" + s + ").v"
    }
    func open(panel: String, data: [String: Any], loc: CLLocation?) {
        var code = ""
        if let l = loc { code += "GE_setPos(\(l.coordinate.latitude),\(l.coordinate.longitude),\(Int(l.horizontalAccuracy)),\(l.altitude),\(Int(max(0, l.verticalAccuracy))));" }
        code += "GE_open(\(js(panel)),\(js(data)));true"
        guard ready else {
            pending = code
            if !loading { prepare() }
            return
        }
        // 先確認網頁還活著（0.6 秒內沒回應 → 立即重載手機內的套件）
        var answered = false
        web.evaluateJavaScript(code) { [weak self] r, err in
            answered = true
            if err == nil { Perf.shared.panelContent() } else { self?.recover(code) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in if !answered { self?.recover(code) } }
    }
    private func recover(_ code: String) {
        guard ready else { return }
        ready = false; pending = code
        onState?("面板重新載入中…")
        if FileManager.default.fileExists(atPath: PanelWeb.file.path) { loadBundle() } else { loadRemote() }
    }
    func hide() { if ready { web.evaluateJavaScript("window.GE_hide && GE_hide()", completionHandler: nil) } }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any] else { return }
        if (m["type"] as? String) == "ready" {
            ready = true; loading = false
            Perf.shared.time("面板網頁載入", (CACurrentMediaTime() - loadT) * 1000)
            if let p = pending {
                pending = nil
                web.evaluateJavaScript(p) { _, _ in Perf.shared.panelContent() }
            }
            onReady?()
            return
        }
        host?.handle(m)
    }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { loadFailed() }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { loadFailed() }
    private func loadFailed() {
        loading = false
        onState?("面板載入失敗，請按「重試」")
    }
    func retry() { if FileManager.default.fileExists(atPath: PanelWeb.file.path) { loadBundle() } else { loadRemote() } }
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { ready = false; loading = false; retry() }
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
