// 黃金瞳 iOS：AR 雷達主畫面
import UIKit
import ARKit
import CoreLocation

final class RadarViewController: UIViewController, ARSessionDelegate {
    // 感測與服務
    private let arView = ARSCNView()
    private let location = LocationService()
    private let motion = MotionService()
    private let ble = BLEService()
    private let uwb = UWBManager()
    private let detector = PersonDetector()
    private let fusion = FusionEngine()
    let sos = SOSService.shared

    // 狀態
    private var entities: [Entity] = []
    private var lastSync: [String: Any] = [:]
    private var visible = false
    private var syncing = false
    private var syncTimer: Timer?, gaitTimer: Timer?, codeTimer: Timer?
    private var link: CADisplayLink?
    private var myEid: UInt32 = 0
    private var syncError: String?

    // 介面
    private let overlay = UIView()
    private var bubbles: [String: BubbleView] = [:]
    private var lods: [String: Int] = [:]
    private let visBtn = UIButton(type: .system)
    private let statusLbl = PaddingLabel()
    private let noticeLbl = PaddingLabel()
    private let nearBar = UIStackView(), nearScroll = UIScrollView(), nearTitle = UILabel()
    private let edgeLeft = UIStackView(), edgeRight = UIStackView()
    private let sosBtn = UIButton(type: .custom)
    private let boxLayer = CAShapeLayer()
    private var showBoxes = UserDefaults.standard.bool(forKey: "ge.boxes")

    override var prefersStatusBarHidden: Bool { false }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        arView.frame = view.bounds; arView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        arView.automaticallyUpdatesLighting = false
        view.addSubview(arView)
        boxLayer.strokeColor = UIColor(red: 1, green: 0.88, blue: 0.54, alpha: 0.8).cgColor
        boxLayer.fillColor = UIColor.clear.cgColor; boxLayer.lineWidth = 1.5
        view.layer.addSublayer(boxLayer)
        overlay.frame = view.bounds; overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(overlay)
        buildHUD()

        uwb.arSession = arView.session
        uwb.onLog = { [weak self] m in self?.toast(m) }
        location.start(); motion.start()
        sos.attach(location: location, ble: ble)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        runAR()
        link = CADisplayLink(target: self, selector: #selector(tick)); link?.preferredFramesPerSecond = 30
        link?.add(to: .main, forMode: .common)
        syncTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.doSync() }
        gaitTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.evaluateGait() }
        codeTimer = Timer.scheduledTimer(withTimeInterval: 240, repeats: true) { [weak self] _ in self?.refreshEid() }
        doSync(); refreshEid()
        if sos.active { openPanel("sos") }
    }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if presentedViewController == nil { stopLoops() }
    }
    private func stopLoops() { link?.invalidate(); syncTimer?.invalidate(); gaitTimer?.invalidate(); codeTimer?.invalidate() }

    private func runAR() {
        guard ARWorldTrackingConfiguration.isSupported else { toast("此裝置不支援 AR，氣泡將以方位顯示"); return }
        let cfg = ARWorldTrackingConfiguration()
        cfg.worldAlignment = .gravity               // NearbyInteraction 相機輔助的要求
        cfg.isCollaborationEnabled = false
        cfg.userFaceTrackingEnabled = false
        cfg.initialWorldMap = nil
        arView.session.run(cfg)
    }

    // MARK: - 同步
    private func doSync() {
        guard !syncing, let loc = location.location, Config.token != nil else { return }
        syncing = true
        var body: [String: Any] = [
            "lat": loc.coordinate.latitude, "lon": loc.coordinate.longitude, "acc": Int(loc.horizontalAccuracy),
            "speed": max(0, loc.speed), "platform": "ios", "uwb": UWBManager.supported ? 1 : 0,
        ]
        if let h = location.heading { body["heading"] = Int(h) }
        if loc.verticalAccuracy > 0 { body["alt"] = loc.altitude; body["alt_acc"] = loc.verticalAccuracy }
        if myEid != 0 { body["ble_eid"] = Int(myEid) }
        if let m = motion.encoded { body["motion"] = m; body["motion_t"] = Int(motion.lastT + fusion.serverOffsetMs) }
        let sentAt = Date().timeIntervalSince1970 * 1000
        Task { @MainActor in
            defer { self.syncing = false }
            do {
                let d = try await API.shared.call("sync", body) as? [String: Any] ?? [:]
                let now = Date().timeIntervalSince1970 * 1000
                if let sm = (d["server_ms"] as? NSNumber)?.doubleValue { self.fusion.serverOffsetMs = sm - (sentAt + now) / 2 }
                self.lastSync = d
                self.entities = (d["entities"] as? [[String: Any]] ?? []).compactMap(Entity.init)
                self.visible = ((d["visible"] as? NSNumber)?.intValue ?? 0) == 1
                for m in d["uwb_inbox"] as? [[String: Any]] ?? [] {
                    if let f = (m["from"] as? NSNumber)?.intValue { self.uwb.receive(from: f, kind: m["kind"] as? String ?? "", payload: m["payload"] as? String ?? "") }
                }
                self.uwb.maintain(candidates: self.entities) { e in Geo.distance(loc.coordinate.latitude, loc.coordinate.longitude, e.lat, e.lon) }
                self.syncError = nil
                self.updateNotice(d)
                self.updateVisButton()
            } catch APIError.unauthorized {
                (UIApplication.shared.delegate as? AppDelegate)?.logout()
            } catch { self.syncError = error.localizedDescription }
        }
    }
    private func refreshEid() {
        Task { @MainActor in
            if let d = try? await API.shared.call("code_mine") as? [String: Any], let c = (d["code"] as? NSNumber)?.uint32Value {
                self.myEid = c; self.ble.setEid(c, sos: self.sos.active)
            }
        }
    }
    private func evaluateGait() {
        ble.prune()
        fusion.evaluate(entities: entities, tracks: detector.tracks, ble: ble.sightings, uwb: uwb.readings, myLoc: location.location)
    }

    // MARK: - 每幀
    @objc private func tick() {
        guard let frame = arView.session.currentFrame else { return }
        let size = arView.bounds.size
        detector.process(frame: frame, viewSize: size)
        let (places, near, edges) = fusion.place(entities: entities, frame: frame, viewSize: size, tracks: detector.tracks,
                                                 uwb: uwb.readings, ble: ble.sightings, myLoc: location.location, heading: location.heading)
        renderBubbles(places)
        renderNear(near); renderEdges(edges)
        if showBoxes {
            let p = UIBezierPath(); detector.tracks.values.forEach { p.append(UIBezierPath(rect: $0.rect)) }; boxLayer.path = p.cgPath
        } else { boxLayer.path = nil }
        var st: [String] = []
        if let l = location.location { st.append("GPS ±\(Int(l.horizontalAccuracy))m") } else { st.append("等待 GPS…") }
        st.append(UWBManager.supported ? "UWB \(uwb.activeCount)" : "無 UWB")
        st.append("藍牙 \(ble.sightings.count)")
        st.append("人物 \(detector.tracks.count)")
        if let e = syncError { st.append("同步失敗：\(e)") }
        statusLbl.text = st.joined(separator: " · ")
        statusLbl.backgroundColor = syncError != nil ? UIColor.systemRed.withAlphaComponent(0.85) : UIColor.black.withAlphaComponent(0.55)
    }

    private func renderBubbles(_ places: [Placement]) {
        var seen = Set<String>()
        // 防重疊：近者優先，遠者往上推
        var items = places.sorted { $0.distance < $1.distance }.map { p -> (Placement, CGRect, Int, CGFloat) in
            let de = BubbleMath.effD(p.distance); let lod = BubbleMath.nextLod(de, lods[p.entity.id]); lods[p.entity.id] = lod
            let sc = CGFloat(BubbleMath.scale(de))
            let w: CGFloat = (lod == 1 ? 250 : lod == 2 ? 170 : 46) * sc, h: CGFloat = (lod == 3 ? 46 : 58) * sc
            return (p, CGRect(x: p.point.x - w / 2, y: p.point.y - h, width: w, height: h), lod, sc)
        }
        for i in 0..<items.count { for j in 0..<i where items[i].1.intersects(items[j].1) { items[i].1.origin.y = items[j].1.minY - items[i].1.height - 4 } }
        let topLimit: CGFloat = view.safeAreaInsets.top + 96
        for (p, r0, lod, sc) in items {
            var r = r0; if r.minY < topLimit { r.origin.y = topLimit }
            r.origin.x = max(6, min(view.bounds.width - r.width - 6, r.origin.x))
            seen.insert(p.entity.id)
            let b: BubbleView
            if let existing = self.bubbles[p.entity.id] { b = existing } else {
                b = BubbleView(); b.onTap = { [weak self] e in self?.openEntity(e) }; self.overlay.addSubview(b); self.bubbles[p.entity.id] = b
            }
            b.configure(entity: p.entity, method: p.method, distance: p.distance, lod: lod)
            b.alpha = CGFloat(BubbleMath.opacity(BubbleMath.effD(p.distance)))
            b.layer.zPosition = CGFloat(10000 - p.distance)
            b.bounds = CGRect(x: 0, y: 0, width: r.width / sc, height: r.height / sc)
            b.center = CGPoint(x: r.midX, y: r.midY)
            b.transform = CGAffineTransform(scaleX: sc, y: sc)
            b.isHidden = false
        }
        for (k, v) in bubbles where !seen.contains(k) { v.isHidden = true }
    }

    private var nearKey = ""
    private func renderNear(_ list: [NearItem]) {
        let key = list.map { "\($0.entity.id):\(Int($0.distance)):\($0.source)" }.joined(separator: ",")
        guard key != nearKey else { return }; nearKey = key
        nearBar.arrangedSubviews.forEach { $0.removeFromSuperview() }
        nearScroll.isHidden = list.isEmpty; nearTitle.isHidden = list.isEmpty
        for n in list {
            let b = UIButton(type: .system)
            b.setTitle("\(n.entity.name.prefix(10))  \(n.entity.kind == "building" ? n.source : "約 \(max(1, Int(n.distance.rounded())))m · \(n.source)")", for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 14, weight: .bold)
            b.setTitleColor(UIColor(white: 0.1, alpha: 1), for: .normal)
            b.backgroundColor = .white; b.layer.cornerRadius = 20; b.layer.borderWidth = 2; b.layer.borderColor = BubbleView.color(n.entity.kind).cgColor
            b.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
            let e = n.entity
            b.addAction(UIAction { [weak self] _ in self?.openEntity(e) }, for: .touchUpInside)
            nearBar.addArrangedSubview(b)
        }
    }
    private var edgeKey = ""
    private func renderEdges(_ list: [EdgeItem]) {
        let key = list.map { "\($0.entity.id)\($0.left)\(Int($0.distance))" }.joined()
        guard key != edgeKey else { return }; edgeKey = key
        [edgeLeft, edgeRight].forEach { s in s.arrangedSubviews.forEach { $0.removeFromSuperview() } }
        for (i, e) in list.sorted(by: { $0.distance < $1.distance }).enumerated() where i < 8 {
            let l = PaddingLabel(); l.font = .systemFont(ofSize: 12, weight: .semibold); l.textColor = .white
            l.backgroundColor = UIColor.black.withAlphaComponent(0.65); l.layer.cornerRadius = 12; l.clipsToBounds = true
            l.layer.borderColor = BubbleView.color(e.entity.kind).cgColor; l.layer.borderWidth = 1.5
            l.text = e.left ? "‹ \(e.entity.name.prefix(8)) \(Int(e.distance))m" : "\(e.entity.name.prefix(8)) \(Int(e.distance))m ›"
            (e.left ? edgeLeft : edgeRight).addArrangedSubview(l)
        }
    }

    // MARK: - 介面
    private func buildHUD() {
        let g = view.safeAreaLayoutGuide
        visBtn.titleLabel?.font = .systemFont(ofSize: 14, weight: .bold)
        visBtn.layer.cornerRadius = 18; visBtn.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        visBtn.addAction(UIAction { [weak self] _ in self?.toggleVisible() }, for: .touchUpInside)
        updateVisButton()
        statusLbl.font = .systemFont(ofSize: 12); statusLbl.textColor = .white; statusLbl.numberOfLines = 2
        statusLbl.layer.cornerRadius = 10; statusLbl.clipsToBounds = true
        noticeLbl.font = .systemFont(ofSize: 13); noticeLbl.textColor = .white; noticeLbl.numberOfLines = 0
        noticeLbl.backgroundColor = UIColor(white: 0.1, alpha: 0.85); noticeLbl.layer.cornerRadius = 10; noticeLbl.clipsToBounds = true; noticeLbl.isHidden = true
        let menu = UIButton(type: .system); menu.setTitle("⋯", for: .normal); menu.titleLabel?.font = .systemFont(ofSize: 26, weight: .bold); menu.tintColor = .white
        menu.backgroundColor = UIColor.black.withAlphaComponent(0.55); menu.layer.cornerRadius = 20
        menu.showsMenuAsPrimaryAction = true
        menu.menu = UIMenu(children: [
            UIAction(title: "信標模式（顯示定位碼）") { [weak self] _ in self?.openPanel("beacon") },
            UIAction(title: "建築、樓層與定位碼") { [weak self] _ in self?.openPanel("codes") },
            UIAction(title: "屏蔽區") { [weak self] _ in self?.openPanel("zones") },
            UIAction(title: "連線診斷") { [weak self] _ in self?.openPanel("diag") },
            UIAction(title: "顯示 / 隱藏人物偵測框") { [weak self] _ in guard let s = self else { return }; s.showBoxes.toggle(); UserDefaults.standard.set(s.showBoxes, forKey: "ge.boxes") },
            UIAction(title: "伺服器設定") { [weak self] _ in self?.askServer() },
        ])
        let top = UIStackView(arrangedSubviews: [visBtn, UIView(), menu]); top.axis = .horizontal; top.spacing = 8
        [top, statusLbl, noticeLbl].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; view.addSubview($0) }

        // 底部導覽
        let nav = UIStackView(); nav.axis = .horizontal; nav.distribution = .fillEqually
        nav.backgroundColor = UIColor(white: 0.05, alpha: 0.92)
        for (t, p) in [("訊息", "chats"), ("店家", "shops"), ("救援", "rescue"), ("我的", "me")] {
            let b = UIButton(type: .system); b.setTitle(t, for: .normal); b.tintColor = p == "rescue" ? UIColor(red: 1, green: 0.54, blue: 0.5, alpha: 1) : .white
            b.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
            b.addAction(UIAction { [weak self] _ in self?.openPanel(p) }, for: .touchUpInside)
            nav.addArrangedSubview(b)
        }
        // SOS：長按 2.5 秒
        sosBtn.setTitle("SOS", for: .normal); sosBtn.titleLabel?.font = .systemFont(ofSize: 17, weight: .heavy)
        sosBtn.backgroundColor = UIColor(red: 0.9, green: 0.22, blue: 0.21, alpha: 1); sosBtn.layer.cornerRadius = 32
        sosBtn.layer.borderColor = UIColor.white.cgColor; sosBtn.layer.borderWidth = 3
        let lp = UILongPressGestureRecognizer(target: self, action: #selector(sosLong(_:))); lp.minimumPressDuration = 2.5
        sosBtn.addGestureRecognizer(lp)
        sosBtn.addAction(UIAction { [weak self] _ in
            guard let s = self else { return }
            if s.sos.active { s.openPanel("sos") } else { s.toast("緊急求救：請按住 SOS 約 3 秒") }
        }, for: .touchUpInside)

        nearTitle.text = "就在你附近（距離太近，GPS 無法判斷方向）"; nearTitle.font = .systemFont(ofSize: 12, weight: .bold); nearTitle.textColor = .white
        nearBar.axis = .horizontal; nearBar.spacing = 8
        nearScroll.addSubview(nearBar); nearScroll.showsHorizontalScrollIndicator = false
        nearBar.translatesAutoresizingMaskIntoConstraints = false
        edgeLeft.axis = .vertical; edgeRight.axis = .vertical; edgeLeft.spacing = 6; edgeRight.spacing = 6
        edgeLeft.alignment = .leading; edgeRight.alignment = .trailing
        [nav, sosBtn, nearScroll, nearTitle, edgeLeft, edgeRight].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; view.addSubview($0) }
        nearScroll.isHidden = true; nearTitle.isHidden = true

        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: g.topAnchor, constant: 8), top.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 10), top.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -10),
            menu.widthAnchor.constraint(equalToConstant: 40), menu.heightAnchor.constraint(equalToConstant: 40),
            statusLbl.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6), statusLbl.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 10), statusLbl.trailingAnchor.constraint(lessThanOrEqualTo: g.trailingAnchor, constant: -10),
            noticeLbl.topAnchor.constraint(equalTo: statusLbl.bottomAnchor, constant: 6), noticeLbl.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 10), noticeLbl.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -10),
            nav.leadingAnchor.constraint(equalTo: view.leadingAnchor), nav.trailingAnchor.constraint(equalTo: view.trailingAnchor), nav.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            nav.topAnchor.constraint(equalTo: g.bottomAnchor, constant: -56),
            sosBtn.widthAnchor.constraint(equalToConstant: 64), sosBtn.heightAnchor.constraint(equalToConstant: 64),
            sosBtn.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12), sosBtn.bottomAnchor.constraint(equalTo: nav.topAnchor, constant: -12),
            nearScroll.leadingAnchor.constraint(equalTo: sosBtn.trailingAnchor, constant: 10), nearScroll.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -8),
            nearScroll.bottomAnchor.constraint(equalTo: nav.topAnchor, constant: -14), nearScroll.heightAnchor.constraint(equalToConstant: 44),
            nearTitle.leadingAnchor.constraint(equalTo: nearScroll.leadingAnchor), nearTitle.bottomAnchor.constraint(equalTo: nearScroll.topAnchor, constant: -4),
            nearBar.leadingAnchor.constraint(equalTo: nearScroll.contentLayoutGuide.leadingAnchor), nearBar.trailingAnchor.constraint(equalTo: nearScroll.contentLayoutGuide.trailingAnchor),
            nearBar.topAnchor.constraint(equalTo: nearScroll.contentLayoutGuide.topAnchor), nearBar.bottomAnchor.constraint(equalTo: nearScroll.contentLayoutGuide.bottomAnchor),
            nearBar.heightAnchor.constraint(equalTo: nearScroll.frameLayoutGuide.heightAnchor),
            edgeLeft.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 6), edgeLeft.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: 60),
            edgeRight.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -6), edgeRight.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: 60),
        ])
    }

    private func updateVisButton() {
        visBtn.setTitle(visible ? "雷達：探索中" : "雷達：已隱身", for: .normal)
        visBtn.backgroundColor = visible ? UIColor(red: 0.79, green: 0.59, blue: 0.11, alpha: 1) : UIColor(red: 0.48, green: 0.12, blue: 0.12, alpha: 0.9)
        visBtn.setTitleColor(visible ? UIColor(white: 0.1, alpha: 1) : .white, for: .normal)
    }
    private func toggleVisible() {
        Task { @MainActor in
            do {
                let d = try await API.shared.call("update_profile", ["is_visible": visible ? 0 : 1]) as? [String: Any]
                visible = ((d?["is_visible"] as? NSNumber)?.intValue ?? 0) == 1
                updateVisButton(); toast(visible ? "已公開：附近開啟雷達的人可以看到你" : "已隱身：位置已從伺服器移除")
                doSync()
            } catch { toast(error.localizedDescription) }
        }
    }
    private func updateNotice(_ d: [String: Any]) {
        var t = ""
        if ((d["visible"] as? NSNumber)?.intValue ?? 0) == 0 { t = "你目前是隱身狀態：別人看不到你，你也看不到附近的人與車。點左上「雷達」開啟。" }
        else if let z = d["zone"] as? String { t = "你在屏蔽區「\(z)」內：位置不會公開，也不會被記錄。" }
        if (d["drive_lock"] as? Bool) == true { t = "車速超過 15 km/h：互動已鎖定。" }
        noticeLbl.text = t.isEmpty ? nil : "  \(t)  "; noticeLbl.isHidden = t.isEmpty
    }
    @objc private func sosLong(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        openPanel("sos", data: ["start": true])
    }

    // MARK: - 面板（嵌入網頁介面）
    func openEntity(_ e: Entity) {
        switch e.kind {
        case "building": openPanel("building", data: ["id": e.ref])
        case "sos": openPanel("sosd", data: ["id": e.ref])
        case "merchant": openPanel("entity", data: ["entity": e.raw])
        default: openPanel("entity", data: ["entity": e.raw])
        }
    }
    func openPanel(_ p: String, data: [String: Any] = [:]) {
        guard presentedViewController == nil else { return }
        var d = data
        d["entities"] = entities.map { $0.raw }
        if !lastSync.isEmpty { d["sync"] = ["place": lastSync["place"] ?? NSNull(), "drive_lock": lastSync["drive_lock"] ?? false] }
        let vc = WebPanelController(panel: p, data: d, location: location.location, heading: location.heading)
        vc.onSOS = { [weak self] active, details in
            guard let s = self else { return }
            if active { s.sos.start(details: details, eid: s.myEid) } else { s.sos.stop(eid: s.myEid) }
        }
        vc.modalPresentationStyle = .pageSheet
        if let sheet = vc.sheetPresentationController { sheet.detents = [.large()]; sheet.prefersGrabberVisible = true }
        present(vc, animated: true)
    }
    private func askServer() {
        let a = UIAlertController(title: "伺服器網址", message: "黃金瞳網站的網址（結尾為 /goldeneyes/）", preferredStyle: .alert)
        a.addTextField { $0.text = Config.server; $0.keyboardType = .URL; $0.autocapitalizationType = .none }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        a.addAction(UIAlertAction(title: "儲存", style: .default) { _ in if let t = a.textFields?.first?.text, t.hasPrefix("https://") { Config.server = t } })
        present(a, animated: true)
    }
    func toast(_ text: String) {
        let l = PaddingLabel(); l.text = "  \(text)  "; l.numberOfLines = 0; l.textAlignment = .center
        l.font = .systemFont(ofSize: 14); l.textColor = .white; l.backgroundColor = UIColor.black.withAlphaComponent(0.85)
        l.layer.cornerRadius = 12; l.clipsToBounds = true; l.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(l)
        NSLayoutConstraint.activate([l.centerXAnchor.constraint(equalTo: view.centerXAnchor), l.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 120),
                                     l.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.88)])
        UIView.animate(withDuration: 0.3, delay: 2.6, options: []) { l.alpha = 0 } completion: { _ in l.removeFromSuperview() }
    }
}

final class PaddingLabel: UILabel {
    var insets = UIEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }
    override var intrinsicContentSize: CGSize { let s = super.intrinsicContentSize; return CGSize(width: s.width + insets.left + insets.right, height: s.height + insets.top + insets.bottom) }
}
