// 黃金瞳 iOS：氣泡元件、網頁面板、緊急求救服務、App 進入點
import UIKit
import WebKit
import CoreLocation

// MARK: - 氣泡
final class BubbleView: UIView {
    var onTap: ((Entity) -> Void)?
    private var entity: Entity?
    private let card = UIView(), avatar = UILabel(), title = UILabel(), sub = UILabel(), badge = PaddingLabel()
    private var key = ""

    static func color(_ kind: String) -> UIColor {
        switch kind {
        case "vehicle": return UIColor(red: 0.12, green: 0.64, blue: 0.64, alpha: 1)
        case "merchant": return UIColor(red: 0.88, green: 0.40, blue: 0.31, alpha: 1)
        case "device": return UIColor(red: 0.36, green: 0.49, blue: 0.98, alpha: 1)
        case "building": return UIColor(red: 0.55, green: 0.36, blue: 0.96, alpha: 1)
        case "sos": return UIColor(red: 0.90, green: 0.22, blue: 0.21, alpha: 1)
        default: return UIColor(red: 0.79, green: 0.59, blue: 0.11, alpha: 1)
        }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        card.backgroundColor = UIColor(white: 1, alpha: 0.96); card.layer.cornerRadius = 16; card.layer.borderWidth = 2
        card.layer.shadowColor = UIColor.black.cgColor; card.layer.shadowOpacity = 0.35; card.layer.shadowRadius = 8; card.layer.shadowOffset = CGSize(width: 0, height: 4)
        avatar.textAlignment = .center; avatar.textColor = .white; avatar.font = .systemFont(ofSize: 15, weight: .heavy); avatar.layer.cornerRadius = 17; avatar.clipsToBounds = true
        title.font = .systemFont(ofSize: 14, weight: .heavy); title.textColor = UIColor(white: 0.1, alpha: 1)
        sub.font = .systemFont(ofSize: 12); sub.textColor = UIColor(white: 0.35, alpha: 1)
        badge.font = .systemFont(ofSize: 10, weight: .bold); badge.textColor = .white; badge.layer.cornerRadius = 8; badge.clipsToBounds = true
        badge.insets = UIEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        addSubview(card); [avatar, title, sub, badge].forEach { card.addSubview($0) }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func tap() { if let e = entity { onTap?(e) } }

    func configure(entity e: Entity, method: PlaceMethod, distance: Double, lod: Int) {
        entity = e
        let k = "\(e.id)|\(e.name)|\(e.text)|\(method.rawValue)|\(Int(distance))|\(lod)"
        guard k != key else { return }; key = k
        let c = BubbleView.color(e.kind)
        card.layer.borderColor = c.cgColor; avatar.backgroundColor = c
        avatar.text = String(e.name.prefix(1))
        let floor = (e.floorLabel?.isEmpty == false) ? "\(e.floorLabel!) · " : ""
        title.text = e.name
        sub.text = lod == 1 ? "\(floor)\(Int(distance.rounded()))m · \(e.text)" : "\(floor)\(Int(distance.rounded()))m"
        badge.text = method.rawValue
        badge.backgroundColor = method.verified ? UIColor(red: 0.11, green: 0.48, blue: 0.23, alpha: 1) : (method == .single ? UIColor.systemOrange : UIColor.gray)
        card.layer.borderWidth = method.verified ? 3 : 2
        card.alpha = method == .gps ? 0.88 : 1
        title.isHidden = lod == 3; sub.isHidden = lod == 3; badge.isHidden = lod == 3
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        card.frame = bounds
        let h = bounds.height
        avatar.frame = CGRect(x: 6, y: (h - 34) / 2, width: 34, height: 34)
        if title.isHidden { avatar.frame.origin.x = (bounds.width - 34) / 2; card.layer.cornerRadius = h / 2; return }
        card.layer.cornerRadius = 16
        let x: CGFloat = 46, w = bounds.width - x - 8
        badge.sizeToFit()
        title.frame = CGRect(x: x, y: 6, width: w - badge.bounds.width - 4, height: 18)
        badge.frame.origin = CGPoint(x: bounds.width - badge.bounds.width - 8, y: 7)
        sub.frame = CGRect(x: x, y: 26, width: w, height: h - 30)
        sub.numberOfLines = 2
    }
}

// MARK: - 網頁面板（訊息、店家、我的、SOS…沿用網頁介面）
final class WebPanelController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private let panel: String, data: [String: Any], loc: CLLocation?, heading: Double?
    private var web: WKWebView!
    var onSOS: ((Bool, [String: Any]) -> Void)?
    var onLogin: ((String) -> Void)?

    init(panel: String, data: [String: Any] = [:], location: CLLocation? = nil, heading: Double? = nil) {
        self.panel = panel; self.data = data; self.loc = location; self.heading = heading
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1)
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
        if let url = URL(string: Config.server + "index.html?embed=1&native=ios#" + frag) { web.load(URLRequest(url: url)) }
        isModalInPresentation = panel == "auth"
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let type = m["type"] as? String else { return }
        switch type {
        case "close": dismiss(animated: true)
        case "login":
            if let t = m["token"] as? String { Config.token = t; onLogin?(t) }
        case "logout": dismiss(animated: false) { (UIApplication.shared.delegate as? AppDelegate)?.logout() }
        case "sos": onSOS?((m["active"] as? Bool) ?? false, [:])
        case "sos_details": if let d = m["details"] as? [String: Any] { SOSService.shared.details = d }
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
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.overrideUserInterfaceStyle = .dark
        showRoot()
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
        window?.rootViewController?.dismiss(animated: false)
        showRoot()
    }
}
