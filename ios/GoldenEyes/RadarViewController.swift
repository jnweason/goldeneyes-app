// 黃金瞳 iOS：AR 雷達主畫面
import UIKit
import ARKit
import CoreLocation
import AVFoundation
import AudioToolbox
import UserNotifications

final class RadarViewController: UIViewController, ARSessionDelegate, PanelHost {
    // 感測與服務
    private let arView = ARSCNView()
    private let location = LocationService()
    private let motion = MotionService()
    private let ble = BLEService()
    private let uwb = UWBManager()
    private let detector = PersonDetector()
    private let fusion = FusionEngine()
    private let push = PushClient()
    private var syncAgain = false
    // GE-Sonar 聲波測距＋合成孔徑定位
    private let sonar = SonarLink()
    private var locators: [Int: PeerLocator] = [:]
    private var sonarFails: [Int: Int] = [:]
    private var noSonarUntil: [Int: Date] = [:]
    /// 每位對象下次可測距時間（已定位者每 1 秒、定位中每 0.3 秒、失敗後 1 秒）：避免聲波運算佔滿 CPU
    private var sonarNext: [Int: Date] = [:]
    private var tickN = 0
    /// 附近用戶回報的狀態（版本、麥克風、附近互動權限、是否在雷達畫面），經即時推播每 3 秒更新
    private var peerCap: [Int: (s: String, t: Date)] = [:]
    /// 我的狀態字串：v版本,m麥克風,u附近互動,f雷達畫面
    private var myCap: String {
        let fg = loopsOn && UIApplication.shared.applicationState == .active
        let u = !UWBManager.supported ? 2 : (uwb.permissionDenied ? 0 : 1)
        return "v\(Config.version),m\(SonarEngine.shared.running ? 1 : 0),u\(u),f\(fg ? 1 : 0)"
    }
    private var lastSonarTry = Date.distantPast
    private var lastMoveSent = Date.distantPast
    private var lastMoveSpeed = -1.0
    private var hints: [String] = []                 // 感知執行緒產生、主執行緒顯示
    private var pHints: [String] = []                // 只在感知執行緒使用
    private var loopsOn = false
    // v1.5.4 感知執行緒：人物追蹤、身分比對、聲波定位、標籤位置都在這裡算；主執行緒只負責把結果畫上去
    private let perceptQ = DispatchQueue(label: "ge.percept", qos: .userInitiated)
    private var perceptBusy = false
    private var perceptStartT: CFTimeInterval = 0
    private var lastApplyT: CFTimeInterval = 0
    struct LocSum { let converged: Bool; let bound: Bool; let lastRangeT: Date }
    private var locSum: [Int: LocSum] = [:]          // 主執行緒用（聲波排程）
    private var lastCounts = (person: 0, vehicle: 0)
    private var serverOffsetMs = 0.0
    private var pLidarOn = false                     // 感知執行緒的 LiDAR 狀態
    struct PerceptIn {
        let frame: ARFrame; let size: CGSize; let entities: [Entity]; let shown: [Entity]
        let uwb: [Int: UWBReading]; let ble: [UInt32: BLESighting]; let loc: CLLocation?; let heading: Double?
        let showBoxes: Bool; let runSonar: Bool
    }
    struct PerceptOut {
        var places: [Placement] = []; var near: [NearItem] = []; var edges: [EdgeItem] = []
        var wantPlanes = true
        var boxes: [CGRect]? = nil; var counts = (person: 0, vehicle: 0); var hints: [String] = []
        var locSum: [Int: LocSum] = [:]; var wantLidar = false; var fps = 30
    }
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
    private var hasLidar = false
    private var fastSync = false
    private var lastSyncAt = Date.distantPast
    /// 雷達畫面是否顯示附近的人、車、店家（我的 → 顯示附近；預設隱藏，求救訊號一律顯示）
    private var showNearby = UserDefaults.standard.bool(forKey: "ge.showNearby")
    private var serverVersion = ""

    // 介面
    private let overlay = UIView()
    private var bubbles: [String: BubbleView] = [:]
    private var lods: [String: Int] = [:]
    private let visBtn = UIButton(type: .system)
    private let statusLbl = PaddingLabel()
    private let noticeLbl = PaddingLabel()
    private let nearBar = UIStackView(), nearScroll = UIScrollView(), nearTitle = UILabel()
    private let edgeLeft = UIStackView(), edgeRight = UIStackView()
    private let sosBtn = SOSHoldButton()
    private let boxLayer = CAShapeLayer()
    private var showBoxes = UserDefaults.standard.bool(forKey: "ge.boxes")

    override var prefersStatusBarHidden: Bool { false }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    // 底部的 SOS 按鈕優先於系統手勢（避免按住時被首頁手勢搶走）
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .bottom }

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
        detector.resultQueue = perceptQ
        Perf.shared.start()
        askNotifyPermission()
        setupPanelHost()               // 雷達畫面內的滑出面板（網頁固定在裡面，不再搬動）
        PanelWeb.shared.prepare()      // 預載面板網頁（手機內建套件），按鈕可立即開啟
        uwb.onLog = { [weak self] m in self?.toast(m) }
        location.start(); motion.start()
        sos.attach(location: location, ble: ble)

        // 聲波測距：協調訊息經即時推播中繼（不經過 PHP，延遲 = 網路單程）
        sonar.send = { [weak self] to, data in self?.push.relay(to: to, data: data) }
        sonar.onRange = { [weak self] peer, d in self?.gotRange(peer, d) }
        sonar.onFail = { [weak self] peer in
            guard let s = self else { return }
            s.sonarFails[peer, default: 0] += 1
            s.sonarNext[peer] = Date().addingTimeInterval(1.0)
            if s.sonarFails[peer, default: 0] >= 4 { s.noSonarUntil[peer] = Date().addingTimeInterval(30); s.sonarFails[peer] = 0 }
        }
        push.onRelay = { [weak self] from, data in self?.sonar.handle(from: from, data: data) }
        push.onRelayFail = { [weak self] to in self?.noSonarUntil[to] = Date().addingTimeInterval(20) }
        push.onMove = { [weak self] from, sp, cap in
            guard let s = self else { return }
            s.perceptQ.async { s.locators[from]?.targetSpeed = Float(sp) + 0.03 }
            if let cap { s.peerCap[from] = (cap, Date()) }
        }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(appBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(appForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    // MARK: - 背景執行
    /// 允許背景執行：螢幕關閉或切到其他 App 時，持續定位、同步、即時推播、回應聲波測距與藍牙信標，讓附近的人能辨識你
    @objc private func appBackground() {
        if Config.bgAllowed && Config.token != nil { location.keepAlive(true); if !sos.active { location.lowPower(true) } }
        else { stopLoops(); SonarEngine.shared.stop() }
    }
    @objc private func appForeground() {
        MsgNotify.shared.refresh()
        let n = msgCount; msgCount = -1; setUnread(n)
        if !sos.active { location.keepAlive(false) }
        location.lowPower(false)
        if !loopsOn && view.window != nil && presentedViewController == nil { startLoops() }
        sonarOnDemand()
    }
    /// v1.5.7 省電：60 m 內（或藍牙偵測到）有使用手機的黃金瞳用戶時才開麥克風聲波；沒人 30 秒後關閉
    private var sonarIdleSince: Date?
    private func sonarOnDemand() {
        let loc = location.location
        let need = entities.contains { e in
            guard e.movable, e.platform == "ios" || e.platform == "android" else { return false }
            if let id = e.bleEid, ble.sightings[UInt32(truncatingIfNeeded: id)] != nil { return true }
            return loc.map { Geo.distance($0.coordinate.latitude, $0.coordinate.longitude, e.lat, e.lon) < 60 } ?? false
        }
        if need {
            sonarIdleSince = nil
            if !SonarEngine.shared.running, loopsOn || Config.bgAllowed { startSonar() }
        } else {
            if sonarIdleSince == nil { sonarIdleSince = Date() }
            if SonarEngine.shared.running, let t = sonarIdleSince, Date().timeIntervalSince(t) > 30 { SonarEngine.shared.stop() }
        }
    }
    private func startSonar() {
        AVAudioSession.sharedInstance().requestRecordPermission { ok in
            DispatchQueue.main.async { if ok { SonarEngine.shared.start() } }
        }
    }
    private func gotRange(_ peer: Int, _ d: Double) {
        sonarFails[peer] = 0
        guard let frame = arView.session.currentFrame else { return }
        let T = frame.camera.transform
        let from = simd_float3(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        perceptQ.async {
            let L = self.locators[peer] ?? PeerLocator()
            self.locators[peer] = L
            L.addRange(Float(d), from: from)
        }
    }
    /// 主執行緒：排程聲波測距（一次量一位，未定位的人優先）＋回報步行狀態
    private func sonarSchedule() {
        let nowD = Date()
        let loc = location.location
        // 有面板開著（訊息、店家、我的…）時不主動測距，讓介面保持流暢；仍會回應別人的測距
        if SonarEngine.shared.running, push.connected, !sonar.busy, !panelOpen, presentedViewController == nil, nowD.timeIntervalSince(lastSonarTry) > 0.25 {
            let cands = entities.filter { e in
                guard e.movable, e.platform == "ios" || e.platform == "android" else { return false }
                if let u = noSonarUntil[e.ref], u > nowD { return false }
                if let n = sonarNext[e.ref], n > nowD { return false }
                if let r = uwb.readings[e.ref], nowD.timeIntervalSince(r.t) < 1.5, r.world != nil || r.direction != nil { return false }   // UWB 已精準
                let bleSeen = e.bleEid.map { ble.sightings[UInt32(truncatingIfNeeded: $0)] != nil } ?? false
                let gd = loc.map { Geo.distance($0.coordinate.latitude, $0.coordinate.longitude, e.lat, e.lon) } ?? 999
                return bleSeen || gd < 60
            }.sorted { a, b in
                let la = locSum[a.ref], lb = locSum[b.ref]
                let ca = la?.converged ?? false, cb = lb?.converged ?? false
                if ca != cb { return !ca }
                return (la?.lastRangeT ?? .distantPast) < (lb?.lastRangeT ?? .distantPast)
            }
            if let e = cands.first {
                lastSonarTry = nowD
                let L = locSum[e.ref]
                sonarNext[e.ref] = nowD.addingTimeInterval((L?.converged ?? false) || (L?.bound ?? false) ? 1.0 : 0.3)
                sonar.range(peer: e.ref)
            }
        }
        // 告訴附近的人「我正在走／停下」（讓他們預測我的位置）
        let sp = motion.walkSpeed
        if push.connected, nowD.timeIntervalSince(lastMoveSent) > (abs(sp - lastMoveSpeed) > 0.3 ? 0.5 : 3) {
            push.sendMove(speed: sp, cap: myCap); lastMoveSent = nowD; lastMoveSpeed = sp
        }
    }
    /// 感知執行緒：推進定位、用相機看到的人／車確認對方是誰
    private func sonarPercept(_ i: PerceptIn) {
        let T = i.frame.camera.transform
        let camPos = simd_float3(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        let nowD = Date(), now = CACurrentMediaTime()
        // 2. 推進＋相機確認
        for (ref, L) in locators {
            if nowD.timeIntervalSince(L.lastRangeT) > 20 { locators[ref] = nil; continue }
            L.predict()
            guard let e = i.entities.first(where: { $0.ref == ref }) else { continue }
            let cls = e.kind == "vehicle" ? "vehicle" : "person"
            var best: (id: Int, m: Float, dir: simd_float3, depth: Float, lidar: Bool)? = nil
            var second: Float = 0
            for t in detector.tracks.values where t.cls == cls && t.hits >= 2 {
                let v = t.pos - camPos
                let hd = (v.x * v.x + v.z * v.z).squareRoot()
                guard hd > 0.3 else { continue }
                let dir = simd_float3(v.x / hd, 0, v.z / hd)
                let depth = Float(t.depth)
                let m = L.mass(dir: dir, from: camPos, tolDeg: 7, depth: depth, depthTol: t.lidar ? 0.5 : max(1.0, 0.45 * depth))
                if m > (best?.m ?? 0) { second = best?.m ?? 0; best = (t.id, m, dir, depth, t.lidar) } else if m > second { second = m }
            }
            if let b = best {
                let lidarMatch = b.lidar && abs(b.depth - L.lastRange) < 0.4
                let thr: Float = lidarMatch ? 0.02 : 0.1
                // 唯一且足夠可信：已大致定位（不確定 < 1.5 m）或 LiDAR 距離與聲波距離吻合
                if b.m > thr, b.m > 4 * second, L.spread < 1.5 || lidarMatch {
                    L.addBearing(dir: b.dir, from: camPos, sigmaDeg: 3, depth: b.lidar ? b.depth : nil, depthSigma: 0.3)
                    L.boundTrack = b.id; L.boundT = now
                }
            }
            if let bt = L.boundTrack, detector.tracks[bt] == nil || now - L.boundT > 2.5 { L.boundTrack = nil }
        }
        // 3. 狀態提示（不顯示錯誤標籤，改提示使用者怎麼做）
        var h: [String] = []
        for (ref, L) in locators where !L.converged && L.boundTrack == nil {
            if let e = i.entities.first(where: { $0.ref == ref }) { h.append("\(e.name) \(String(format: "%.1f", L.lastRange))m 定位中（左右移動手機）") }
        }
        pHints = h
    }
    private var sonarViews: [Int: SonarView] {
        var out: [Int: SonarView] = [:]
        for (ref, L) in locators where L.ranges > 0 {
            out[ref] = SonarView(converged: L.converged, mean: L.mean, range: L.lastRange, spread: L.spread, bound: L.boundTrack)
        }
        return out
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !loopsOn { startLoops() }
        sonarOnDemand()
        if sos.active { openPanel("sos") }
    }
    private func startLoops() {
        loopsOn = true
        runAR()
        link = CADisplayLink(target: self, selector: #selector(tick)); link?.preferredFramesPerSecond = 30
        link?.add(to: .main, forMode: .common)
        // 即時推播連線中：有人移動時伺服器會叫醒 App 立刻同步，定時同步放慢為 3 秒（備援）
        // 沒有推播時：附近 100 m 內有人每 1 秒同步，否則每 2 秒
        syncTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let s = self else { return }
            // v1.5.7 省電：有即時推播時，附近（200 m）有人或自己在走 → 每 3 秒；附近沒人且靜止 → 每 8 秒（有人靠近時推播會立即喚醒同步）
            let idle = !s.fastSync && s.motion.walkSpeed < 0.1
            let gap: TimeInterval = s.push.connected ? (idle ? 7.9 : 2.9) : (s.fastSync ? 0.9 : 1.9)
            if Date().timeIntervalSince(s.lastSyncAt) > gap { s.doSync() }
            // 背景時畫面不更新，改由這裡每 3 秒回報狀態（讓附近的人知道我能不能被測距）
            if s.push.connected, Date().timeIntervalSince(s.lastMoveSent) > 3 {
                s.push.sendMove(speed: s.motion.walkSpeed, cap: s.myCap); s.lastMoveSent = Date(); s.lastMoveSpeed = s.motion.walkSpeed
            }
        }
        push.onPoke = { [weak self] _ in
            guard let s = self else { return }
            if s.syncing { s.syncAgain = true } else { s.doSync() }
        }
        push.start()
        gaitTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.evaluateGait() }
        codeTimer = Timer.scheduledTimer(withTimeInterval: 240, repeats: true) { [weak self] _ in self?.refreshEid() }
        doSync(); refreshEid()
    }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if presentedViewController == nil { stopLoops() }
    }
    private func stopLoops() { loopsOn = false; link?.invalidate(); syncTimer?.invalidate(); gaitTimer?.invalidate(); codeTimer?.invalidate(); push.stop() }

    private func runAR() {
        guard ARWorldTrackingConfiguration.isSupported else { toast("此裝置不支援 AR，氣泡將以方位顯示"); return }
        let cfg = ARWorldTrackingConfiguration()
        cfg.worldAlignment = .gravity               // NearbyInteraction 相機輔助的要求
        cfg.isCollaborationEnabled = false
        cfg.userFaceTrackingEnabled = false
        cfg.initialWorldMap = nil
        cfg.planeDetection = [.horizontal]          // 偵測地板：用「腳底與地板交點」算人物實際距離
        // LiDAR 機種（iPhone Pro）：取得畫面深度，人物距離可達公分級
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) { cfg.frameSemantics.insert(.smoothedSceneDepth) }
        else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { cfg.frameSemantics.insert(.sceneDepth) }
        lidarCapable = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        cfg.frameSemantics = []           // LiDAR 只在附近有人（8 m 內）時開啟，省電
        // 30 fps 影像格式：畫面已足夠流暢，相機與影像處理耗電約減半
        let fmts = ARWorldTrackingConfiguration.supportedVideoFormats
        if let f = fmts.filter({ $0.framesPerSecond == 30 }).sorted(by: { $0.imageResolution.width > $1.imageResolution.width }).first(where: { $0.imageResolution.width <= 1920 }) { cfg.videoFormat = f }
        arConfig = cfg
        arView.session.run(cfg)
    }
    private var arConfig: ARWorldTrackingConfiguration?
    private var lidarCapable = false
    private var lidarOn = false
    /// 依附近是否有人切換 LiDAR（不重設 AR 空間）
    private var planesOn = true
    /// 調整 AR 設定：LiDAR 只在附近有人時開；地板偵測找到地板後就關（省電），換樓層時再開
    private func setAR(lidar on: Bool, planes: Bool) {
        guard let cfg = arConfig else { return }
        let l = lidarCapable && on
        guard l != lidarOn || planes != planesOn else { return }
        if l != lidarOn {
            lidarOn = l
            if l {
                if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) { cfg.frameSemantics.insert(.smoothedSceneDepth) }
                else { cfg.frameSemantics.insert(.sceneDepth) }
            } else { cfg.frameSemantics = [] }
            hasLidar = l
        }
        planesOn = planes
        cfg.planeDetection = planes ? [.horizontal] : []
        arView.session.run(cfg)          // 不重設：保留已找到的地板與追蹤
    }
    private func setLidar(_ on: Bool) { setAR(lidar: on, planes: planesOn) }

    // MARK: - 省電與降溫
    private var lastPowerCheck = 0.0
    private var lastCamT: simd_float4x4?
    private var camMoving = false
    private var thermal: ProcessInfo.ThermalState { ProcessInfo.processInfo.thermalState }
    /// 感知執行緒：每 0.5 秒依情況調整偵測頻率、LiDAR、畫面更新率（回傳 LiDAR 要不要開、畫面更新率）
    private var floorFoundY: Float?             // 找到地板時手機的高度（換樓層偵測）
    private var lastPlanes = true
    private func powerTune(_ i: PerceptIn) -> (lidar: Bool, fps: Int, planes: Bool) {
        let now = CACurrentMediaTime()
        let T = i.frame.camera.transform
        if let p = lastCamT {
            // 相機在 0.5 秒內轉動超過約 4 度或移動超過 15 cm 視為移動中
            let a = simd_float3(p.columns.2.x, p.columns.2.y, p.columns.2.z), b = simd_float3(T.columns.2.x, T.columns.2.y, T.columns.2.z)
            let ang = acos(max(-1, min(1, simd_dot(simd_normalize(a), simd_normalize(b)))))
            let mv = simd_distance(simd_float3(p.columns.3.x, p.columns.3.y, p.columns.3.z), simd_float3(T.columns.3.x, T.columns.3.y, T.columns.3.z))
            camMoving = ang > 0.07 || mv > 0.15
        }
        let fps = thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? 24 : 30
        guard now - lastPowerCheck > 0.5 else { return (pLidarOn, fps, lastPlanes) }
        lastPowerCheck = now; lastCamT = T
        // 地板：找到 1 m² 以上、在手機下方的水平面後就停止平面偵測；手機高度變化超過 2 m（換樓層）再重新偵測
        let camY = T.columns.3.y
        let hasFloor = i.frame.anchors.contains { a in
            guard let p = a as? ARPlaneAnchor, p.alignment == .horizontal else { return false }
            return p.extent.x * p.extent.z > 1 && p.transform.columns.3.y < camY - 0.5
        }
        if hasFloor, floorFoundY == nil { floorFoundY = camY }
        if let fy = floorFoundY, abs(camY - fy) > 2 { floorFoundY = nil }
        lastPlanes = floorFoundY == nil
        let movable = i.entities.filter { $0.movable }
        let dists: [Double] = movable.map { e in
            if let r = i.uwb[e.ref], let d = r.distance { return Double(d) }
            if let id = e.bleEid, let s = i.ble[UInt32(truncatingIfNeeded: id)] { return s.dist }
            return i.loc.map { Geo.distance($0.coordinate.latitude, $0.coordinate.longitude, e.lat, e.lon) } ?? 999
        }
        let nearest = dists.min() ?? 9999
        // 偵測頻率（v1.5.7 省電）：100 m 內沒有黃金瞳用戶 → 每 1.5 秒一次；
        // 有人移動或手機在動 → 10 次/秒（追蹤最即時）；都靜止 → 4 次/秒
        var iv: Double = nearest > 100 && !i.showBoxes ? 1.5 : ((detector.anyMoving || camMoving) ? 0.1 : 0.25)
        switch thermal {
        case .serious: iv *= 2.5
        case .critical: iv *= 5
        default: break
        }
        detector.interval = iv
        pLidarOn = lidarCapable && nearest < (pLidarOn ? 10 : 8) && thermal.rawValue < ProcessInfo.ThermalState.serious.rawValue
        return (pLidarOn, fps, lastPlanes)
    }


    // MARK: - 滑出面板（v1.5.5）
    // 以前用系統的彈出視窗（sheet）顯示面板：每次都要把網頁搬進新視窗，系統會等網頁重繪完成才開始動畫，
    // 網頁忙碌時就出現「點了沒反應好幾秒」。現在面板固定在雷達畫面內，網頁從不搬動，
    // 點按 → 立即滑出（純原生動畫），內容同時由手機內的面板套件顯示。
    private let panelHost = UIView(), panelDim = UIView(), panelCard = UIView(), panelGrab = UIView()
    private let panelLoading = UIView(), panelSpinner = UIActivityIndicatorView(style: .medium), panelLoadLbl = UILabel(), panelRetry = UIButton(type: .system)
    private var panelOpen = false
    private let msgDot = UIView(), msgBadge = PaddedLabel()
    private var msgCount = -1                // -1：還不知道（第一次同步不響鈴）
    /// 更新【訊息】未讀提示（綠點閃爍＋紅底則數）
    private func setUnread(_ n: Int) {
        guard n != msgCount else { return }
        let more = msgCount >= 0 && n > msgCount
        msgCount = n
        msgBadge.isHidden = n <= 0; msgDot.isHidden = n <= 0
        msgBadge.text = n > 99 ? "99+" : "\(n)"
        msgDot.layer.removeAllAnimations()
        if n > 0 {
            let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = 1; a.toValue = 0.15
            a.duration = 0.6; a.autoreverses = true; a.repeatCount = .infinity
            msgDot.layer.add(a, forKey: "blink")
        }
        if more { notifyNewMessage(n) }
        updateAppBadge()
        if n <= 0 { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: deliveredMsgIds); deliveredMsgIds = [] }
    }
    private var deliveredMsgIds: [String] = []
    /// v1.5.11 好友申請：數量增加時也發出通知（手機預設通知聲／震動），點通知打開「好友」
    private var friendReqCount = -1
    private func setFriendReq(_ n: Int) {
        guard n != friendReqCount else { return }
        let more = friendReqCount >= 0 && n > friendReqCount
        friendReqCount = n
        if more { postNotify(body: "收到新的好友申請（共 \(n) 個待確認）", panel: "friends", n: max(0, msgCount) + n) }
        updateAppBadge()
    }
    /// App 圖示右上角：未讀訊息＋待確認好友申請
    private func updateAppBadge() { UIApplication.shared.applicationIconBadgeNumber = max(0, msgCount) + max(0, friendReqCount) }
    /// 收到新訊息：使用手機系統的訊息提示聲與震動
    /// - App 開著：播放系統「新訊息」提示音（手機切到靜音時自動只震動，與系統行為一致）
    /// - App 在背景：發出系統通知（使用手機預設通知聲／震動，並顯示在通知中心）
    private func notifyNewMessage(_ n: Int) { postNotify(body: "你有新訊息（共 \(n) 則未讀）", panel: "chats", n: n + max(0, friendReqCount)) }
    private func postNotify(body: String, panel: String, n: Int) {
        MsgNotify.shared.refresh {
            let st = MsgNotify.shared.status
            if st == .authorized || st == .provisional || st == .ephemeral {
                // 前景、背景都交給系統通知：手機預設通知聲＋震動（前景由 MsgNotify 顯示橫幅與聲音）
                let c = UNMutableNotificationContent()
                c.title = "黃金瞳"
                c.body = body
                c.sound = .default
                c.badge = NSNumber(value: n)
                c.threadIdentifier = "ge." + panel
                c.userInfo = ["panel": panel]
                let id = "ge.\(panel).\(Int(Date().timeIntervalSince1970 * 1000))"
                if panel == "chats" { self.deliveredMsgIds.append(id) }
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
            } else {
                if UIApplication.shared.applicationState == .active {
                    // 沒有通知權限：App 開著時播放系統新訊息提示音（靜音時只震動）＋畫面提示
                    AudioServicesPlayAlertSound(SystemSoundID(1007))
                    self.toast((panel == "friends" ? "👋 " : "💬 ") + body)
                }
                if st == .notDetermined { MsgNotify.shared.ask() }
                else if st == .denied { self.askOpenNotifySettings() }
            }
        }
    }
    /// 通知被關閉：提示一次並提供「前往設定」按鈕（iOS 只會詢問一次權限，之後只能到設定手動開啟）
    private var notifyHintShown = false
    private func askOpenNotifySettings() {
        guard !notifyHintShown, UIApplication.shared.applicationState == .active, presentedViewController == nil else { return }
        notifyHintShown = true
        let a = UIAlertController(title: "訊息通知已關閉", message: "你收到了新訊息，但這支 iPhone 關閉了黃金瞳的通知，App 在背景時不會響鈴。\n\n請按「前往設定」→ 開啟「允許通知」與「聲音」。", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "前往設定", style: .default) { _ in
            let s: String
            if #available(iOS 16.0, *) { s = UIApplication.openNotificationSettingsURLString } else { s = UIApplication.openSettingsURLString }
            if let u = URL(string: s) { UIApplication.shared.open(u) }
        })
        a.addAction(UIAlertAction(title: "稍後", style: .cancel))
        present(a, animated: true)
    }
    /// 第一次啟動時詢問通知權限（背景收到訊息時才能提示）
    private func askNotifyPermission() {
        MsgNotify.shared.refresh { if MsgNotify.shared.status == .notDetermined { MsgNotify.shared.ask() } }
        NotificationCenter.default.addObserver(forName: MsgNotify.openChats, object: nil, queue: .main) { [weak self] n in
            guard let self else { return }
            let p = (n.object as? String) ?? "chats"
            let wasOpen = self.panelOpen
            if wasOpen { self.closePanel() }
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasOpen ? 0.3 : 0)) { self.openPanel(p) }
        }
    }
    private var panelBar: UIView?
    private var panelNearSwitch: UISwitch?
    private var panelName = ""
    private static let cream = UIColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1)

    private func setupPanelHost() {
        panelHost.frame = view.bounds; panelHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panelHost.isUserInteractionEnabled = false
        panelDim.frame = panelHost.bounds; panelDim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panelDim.backgroundColor = UIColor.black.withAlphaComponent(0.35); panelDim.alpha = 0
        panelDim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(panelDimTapped)))
        panelCard.backgroundColor = RadarViewController.cream
        panelCard.layer.cornerRadius = 14; panelCard.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]; panelCard.clipsToBounds = true
        let bar = UIView(frame: CGRect(x: 0, y: 7, width: 38, height: 5)); bar.backgroundColor = UIColor(white: 0.75, alpha: 1); bar.layer.cornerRadius = 2.5
        bar.tag = 77; panelGrab.addSubview(bar)
        panelGrab.backgroundColor = RadarViewController.cream
        panelGrab.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(panelPanned(_:))))
        panelCard.addSubview(panelGrab)
        PanelWeb.shared.attach(to: panelCard)
        PanelWeb.shared.host = self
        // 載入中提示（網頁還沒準備好時）
        panelLoading.backgroundColor = RadarViewController.cream
        panelSpinner.startAnimating()
        panelLoadLbl.font = .systemFont(ofSize: 15); panelLoadLbl.textColor = UIColor(white: 0.35, alpha: 1); panelLoadLbl.textAlignment = .center; panelLoadLbl.numberOfLines = 0
        panelRetry.setTitle("重試", for: .normal); panelRetry.titleLabel?.font = .systemFont(ofSize: 16, weight: .bold); panelRetry.isHidden = true
        panelRetry.addAction(UIAction { [weak self] _ in self?.panelRetry.isHidden = true; self?.panelLoadLbl.text = "載入中…"; PanelWeb.shared.retry() }, for: .touchUpInside)
        [panelSpinner, panelLoadLbl, panelRetry].forEach { panelLoading.addSubview($0) }
        panelLoading.isHidden = true
        panelCard.addSubview(panelLoading)
        panelHost.addSubview(panelDim); panelHost.addSubview(panelCard)
        view.addSubview(panelHost)
        PanelWeb.shared.onReady = { [weak self] in self?.panelLoading.isHidden = true }
        PanelWeb.shared.onState = { [weak self] msg in
            guard let self, self.panelOpen else { return }
            self.panelLoading.isHidden = false; self.panelLoadLbl.text = msg; self.panelRetry.isHidden = !msg.contains("重試")
            self.layoutPanelCard()
        }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if panelOpen, view.subviews.last !== panelHost { view.bringSubviewToFront(panelHost) }
        layoutPanelCard()
    }
    private var panelCardHeight: CGFloat { view.bounds.height - view.safeAreaInsets.top - 6 }
    private func layoutPanelCard() {
        let w = view.bounds.width, h = panelCardHeight
        guard w > 0, h > 0 else { return }
        panelCard.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        panelCard.center = CGPoint(x: w / 2, y: view.safeAreaInsets.top + 6 + h / 2)
        if !panelOpen && panelCard.layer.animationKeys() == nil { panelCard.transform = CGAffineTransform(translationX: 0, y: h + 40) }
        panelGrab.frame = CGRect(x: 0, y: 0, width: w, height: 22)
        panelGrab.viewWithTag(77)?.frame.origin.x = (w - 38) / 2
        var top: CGFloat = 22
        if let b = panelBar { b.frame = CGRect(x: 0, y: top, width: w, height: 150); top += 150 }
        let web = PanelWeb.shared.web
        if web.superview === panelCard { web.frame = CGRect(x: 0, y: top, width: w, height: h - top) }
        panelLoading.frame = CGRect(x: 0, y: top, width: w, height: h - top)
        panelSpinner.frame = CGRect(x: (w - 30) / 2, y: 110, width: 30, height: 30)
        panelLoadLbl.frame = CGRect(x: 24, y: 148, width: w - 48, height: 44)
        panelRetry.frame = CGRect(x: (w - 120) / 2, y: 196, width: 120, height: 40)
    }
    /// 「我的」面板上方的原生開關（不受網站版本影響，一定看得到）
    private func makeMeBar() -> UIView {
        let w = view.bounds.width
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: w, height: 150))
        bar.backgroundColor = RadarViewController.cream
        func row(_ title: String, _ sub: String, _ sw: UISwitch, y: CGFloat) {
            let t = UILabel(frame: CGRect(x: 18, y: y + 12, width: w - 100, height: 22)); t.text = title
            t.font = .systemFont(ofSize: 17, weight: .bold); t.textColor = UIColor(white: 0.1, alpha: 1)
            let s = UILabel(frame: CGRect(x: 18, y: y + 35, width: w - 100, height: 34)); s.text = sub
            s.font = .systemFont(ofSize: 12); s.textColor = UIColor(white: 0.4, alpha: 1); s.numberOfLines = 2
            sw.onTintColor = UIColor(red: 0.79, green: 0.59, blue: 0.11, alpha: 1)
            sw.frame.origin = CGPoint(x: w - 18 - 51, y: y + 22)
            [t, s, sw].forEach { bar.addSubview($0) }
        }
        let ns = UISwitch(); ns.isOn = showNearby
        ns.addAction(UIAction { [weak self, weak ns] _ in self?.setShowNearby(ns?.isOn ?? false) }, for: .valueChanged)
        row("顯示附近", "附近清單、側邊提示、店家與大樓（人與車一律顯示）", ns, y: 0)
        panelNearSwitch = ns
        let bs = UISwitch(); bs.isOn = Config.bgAllowed
        bs.addAction(UIAction { [weak bs] _ in Config.bgAllowed = bs?.isOn ?? true }, for: .valueChanged)
        row("背景執行", "螢幕關閉、手機放口袋或使用其他 App 時，仍讓附近的人準確辨識你（使用聲波測距與定位，較耗電）", bs, y: 74)
        let line = UIView(frame: CGRect(x: 0, y: 149, width: w, height: 1)); line.backgroundColor = UIColor(white: 0.85, alpha: 1)
        bar.addSubview(line)
        return bar
    }
    private func setShowNearby(_ on: Bool) {
        showNearby = on; UserDefaults.standard.set(on, forKey: "ge.showNearby")
        nearKey = ""; edgeKey = ""
    }
    private func showPanel(_ p: String, data: [String: Any]) {
        panelName = p
        panelBar?.removeFromSuperview(); panelBar = nil; panelNearSwitch = nil
        if p == "me" { let b = makeMeBar(); panelCard.addSubview(b); panelBar = b }
        let pw = PanelWeb.shared
        pw.visible = true
        panelLoading.isHidden = pw.ready; panelLoadLbl.text = "載入中…"; panelRetry.isHidden = true
        panelOpen = true
        layoutPanelCard()
        panelCard.bringSubviewToFront(panelLoading)
        panelHost.isUserInteractionEnabled = true
        view.bringSubviewToFront(panelHost)
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.panelCard.transform = .identity; self.panelDim.alpha = 1
        }
        DispatchQueue.main.async { Perf.shared.panelOpened() }
        pw.open(panel: p, data: data, loc: location.location)
        // 4 秒還沒好：顯示重試按鈕
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.panelOpen, !self.panelLoading.isHidden else { return }
            self.panelLoadLbl.text = "網路較慢，仍在載入…"; self.panelRetry.isHidden = false
        }
    }
    func closePanel() {
        guard panelOpen else { return }
        panelOpen = false
        view.endEditing(true)
        let h = panelCardHeight
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseIn, .beginFromCurrentState, .allowUserInteraction]) {
            self.panelCard.transform = CGAffineTransform(translationX: 0, y: h + 40); self.panelDim.alpha = 0
        } completion: { _ in
            guard !self.panelOpen else { return }
            self.panelHost.isUserInteractionEnabled = false
            self.panelBar?.removeFromSuperview(); self.panelBar = nil; self.panelNearSwitch = nil
            PanelWeb.shared.panelClosed()
            self.doSync()                       // 看完訊息後立即更新未讀數
        }
    }
    @objc private func panelDimTapped() { closePanel() }
    @objc private func panelPanned(_ g: UIPanGestureRecognizer) {
        let ty = max(0, g.translation(in: view).y)
        switch g.state {
        case .changed: panelCard.transform = CGAffineTransform(translationX: 0, y: ty)
        case .ended, .cancelled:
            if ty > 120 || g.velocity(in: view).y > 900 { closePanel() }
            else { UIView.animate(withDuration: 0.2) { self.panelCard.transform = .identity } }
        default: break
        }
    }
    /// 面板網頁送來的訊息
    func handle(_ m: [String: Any]) {
        guard let type = m["type"] as? String else { return }
        switch type {
        case "close": closePanel()
        case "login": if let t = m["token"] as? String { Config.token = t }
        case "logout": closePanel(); (UIApplication.shared.delegate as? AppDelegate)?.logout()
        case "sos":
            let active = (m["active"] as? Bool) ?? false
            if active { sos.start(details: [:], eid: myEid) } else { sos.stop(eid: myEid) }
        case "sos_details": if let d = m["details"] as? [String: Any] { SOSService.shared.details = d }
        case "friend", "refresh": doSync()
        case "show_nearby": let on = (m["on"] as? Bool) ?? false; panelNearSwitch?.setOn(on, animated: true); setShowNearby(on)
        default: break
        }
    }

    // MARK: - 同步
    private func doSync() {
        guard !syncing, let loc = location.location, Config.token != nil else { return }
        syncing = true; lastSyncAt = Date()
        var body: [String: Any] = [
            "lat": loc.coordinate.latitude, "lon": loc.coordinate.longitude, "acc": Int(loc.horizontalAccuracy),
            "speed": max(0, loc.speed), "platform": "ios", "uwb": UWBManager.supported ? 1 : 0,
        ]
        if let h = location.heading { body["heading"] = Int(h) }
        if loc.verticalAccuracy > 0 { body["alt"] = loc.altitude; body["alt_acc"] = loc.verticalAccuracy }
        if myEid != 0 { body["ble_eid"] = Int(myEid) }
        if let m = motion.encoded { body["motion"] = m; body["motion_t"] = si(motion.lastT + serverOffsetMs) }
        let sentAt = Date().timeIntervalSince1970 * 1000
        Task { @MainActor in
            defer {
                self.syncing = false
                if self.syncAgain { self.syncAgain = false; self.doSync() }
            }
            do {
                let d = try await API.shared.call("sync", body) as? [String: Any] ?? [:]
                let tp = CACurrentMediaTime(); Perf.shared.section = "同步資料處理"
                defer { Perf.shared.time("同步解析", (CACurrentMediaTime() - tp) * 1000); Perf.shared.section = "閒置" }
                let now = Date().timeIntervalSince1970 * 1000
                if let sm = (d["server_ms"] as? NSNumber)?.doubleValue {
                    let off = sm - (sentAt + now) / 2
                    self.serverOffsetMs = off
                    self.perceptQ.async { self.fusion.serverOffsetMs = off }
                }
                self.lastSync = d
                self.entities = (d["entities"] as? [[String: Any]] ?? []).compactMap(Entity.init)
                self.visible = ((d["visible"] as? NSNumber)?.intValue ?? 0) == 1
                for m in d["uwb_inbox"] as? [[String: Any]] ?? [] {
                    if let f = (m["from"] as? NSNumber)?.intValue { self.uwb.receive(from: f, kind: m["kind"] as? String ?? "", payload: m["payload"] as? String ?? "") }
                }
                if let v = d["version"] as? String { self.serverVersion = v }
                Perf.shared.measure("面板準備") { PanelWeb.shared.prepare(version: self.serverVersion) }
                self.fastSync = self.entities.contains { e in e.movable && (Geo.distance(loc.coordinate.latitude, loc.coordinate.longitude, e.lat, e.lon) < 100 || e.bleEid.map { self.ble.sightings[UInt32(truncatingIfNeeded: $0)] != nil } ?? false) }
                // 指名掃描附近用戶的藍牙識別碼（背景中的 iPhone 也偵測得到）
                self.ble.setWatch(Set(self.entities.filter { $0.movable || $0.kind == "sos" }.compactMap { $0.bleEid.map { UInt32(truncatingIfNeeded: $0) } }))
                let seenBle = Set(self.entities.filter { e in e.bleEid.map { self.ble.sightings[UInt32(truncatingIfNeeded: $0)] != nil } ?? false }.map { $0.ref })
                Perf.shared.measure("UWB 維護") { self.uwb.maintain(candidates: self.entities, myDistance: { e in Geo.distance(loc.coordinate.latitude, loc.coordinate.longitude, e.lat, e.lon) }, near: seenBle) }
                self.syncError = nil
                self.updateNotice(d)
                self.updateVisButton()
                self.sonarOnDemand()
                self.setUnread(((d["unread"] as? NSNumber)?.intValue ?? 0) + ((d["pending"] as? NSNumber)?.intValue ?? 0))
                self.setFriendReq((d["friend_req"] as? NSNumber)?.intValue ?? 0)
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
        let ents = entities, bl = ble.sightings, uw = uwb.readings, loc = location.location
        perceptQ.async { self.fusion.evaluate(entities: ents, tracks: self.detector.tracks, ble: bl, uwb: uw, myLoc: loc) }
    }

    // MARK: - 每幀
    @objc private func tick() {
        // 面板（訊息、店家、救援、我的、⋯）開著時畫面被蓋住：暫停影像辨識與標籤運算，把 CPU 讓給介面
        if panelOpen || presentedViewController != nil { return }
        guard let frame = arView.session.currentFrame else { return }
        // 上一幀的感知運算還沒算完：這幀略過（絕不排隊、絕不卡住主執行緒）
        let tn = CACurrentMediaTime()
        // 畫面超過 0.6 秒沒有更新到新結果：先把標籤收起來（寧可暫時不顯示，也不顯示過時的位置）
        if tn - lastApplyT > 0.6, !bubbles.isEmpty { renderBubbles([]) }
        if perceptBusy {
            if tn - perceptStartT < 0.8 { Perf.shared.count("感知略過"); return }
            perceptBusy = false                          // 保險：上一幀卡住超過 0.8 秒就不再等它
        }
        perceptStartT = tn
        tickN &+= 1
        // 人、車、裝置、求救一律即時顯示；店家與大樓由「顯示附近」控制
        let shown = showNearby ? entities : entities.filter { $0.kind != "merchant" && $0.kind != "building" }
        let runSonar = tickN % 3 == 0                    // 粒子濾波 10 Hz 已足夠
        if runSonar { sonarSchedule() }
        let inp = PerceptIn(frame: frame, size: arView.bounds.size, entities: entities, shown: shown, uwb: uwb.readings, ble: ble.sightings,
                            loc: location.location, heading: location.heading, showBoxes: showBoxes, runSonar: runSonar)
        perceptBusy = true
        perceptQ.async { [weak self] in
            guard let self else { return }
            let t0 = CACurrentMediaTime()
            let out = self.percept(inp)
            Perf.shared.time("感知運算", (CACurrentMediaTime() - t0) * 1000)
            DispatchQueue.main.async {
                self.perceptBusy = false
                guard !self.panelOpen, self.presentedViewController == nil else { return }
                let t1 = CACurrentMediaTime()
                Perf.shared.section = "畫面更新（標籤）"
                self.lastApplyT = CACurrentMediaTime()
                self.apply(out)
                Perf.shared.section = "閒置"
                Perf.shared.time("畫面更新", (CACurrentMediaTime() - t1) * 1000)
            }
        }
    }
    /// 感知執行緒：一幀的全部運算
    private func percept(_ i: PerceptIn) -> PerceptOut {
        var o = PerceptOut()
        let tune = powerTune(i)
        o.wantLidar = tune.lidar; o.fps = tune.fps; o.wantPlanes = tune.planes
        detector.process(frame: i.frame, viewSize: i.size)
        detector.predict(frame: i.frame, viewSize: i.size)      // 每幀依相機轉動與目標速度更新框：標籤即時跟隨
        if i.runSonar { sonarPercept(i) }
        let (places, near, edges) = fusion.place(entities: i.shown, frame: i.frame, viewSize: i.size, fy: detector.fyView, tracks: detector.tracks,
                                                 uwb: i.uwb, ble: i.ble, myLoc: i.loc, heading: i.heading, sonar: sonarViews)
        o.places = places; o.near = near; o.edges = edges
        if i.showBoxes { o.boxes = detector.tracks.values.map { $0.rect } }
        o.counts = detector.lastCount
        o.hints = pHints
        o.locSum = locators.mapValues { LocSum(converged: $0.converged, bound: $0.boundTrack != nil, lastRangeT: $0.lastRangeT) }
        return o
    }
    /// 主執行緒：把感知結果畫到畫面上（只做輕量的畫面更新）
    private func apply(_ o: PerceptOut) {
        setAR(lidar: o.wantLidar, planes: o.wantPlanes)
        if link?.preferredFramesPerSecond != o.fps { link?.preferredFramesPerSecond = o.fps; arView.preferredFramesPerSecond = o.fps }
        locSum = o.locSum; hints = o.hints; lastCounts = o.counts
        renderBubbles(o.places)
        renderNear(showNearby ? o.near : o.near.filter { $0.entity.kind == "sos" })
        renderEdges(showNearby ? o.edges : o.edges.filter { $0.entity.kind == "sos" })
        if let bx = o.boxes {
            let p = UIBezierPath(); bx.forEach { p.append(UIBezierPath(roundedRect: $0, cornerRadius: 6)) }; boxLayer.path = p.cgPath
        } else if boxLayer.path != nil { boxLayer.path = nil }
        var st: [String] = []
        if let l = location.location { st.append("GPS ±\(Int(l.horizontalAccuracy))m") } else { st.append("等待 GPS…") }
        st.append(UWBManager.supported ? "UWB \(uwb.activeCount)" : "無 UWB")
        st.append("藍牙 \(ble.sightings.count)")
        st.append("人 \(lastCounts.person) · 車 \(lastCounts.vehicle)")
        if hasLidar { st.append("LiDAR") }
        if thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue { st.append("🌡降溫模式") }
        if let ms = NetStats.shared.median { st.append("伺服器 \(Int(ms)) ms" + (NetStats.shared.srvAvg.map { "（主機 \(Int($0.rounded())) ms）" } ?? "")) }
        if push.connected { st.append("⚡即時") }
        if !showNearby { st.append("附近清單已隱藏") }
        if SonarEngine.shared.running { st.append("聲波 \(sonar.stats.ok)") }
        if let e = syncError { st.append("同步失敗：\(e)") }
        if let h = hints.first { st.append(h) }
        let stText = st.joined(separator: " · ")
        if statusLbl.text != stText { statusLbl.text = stText }
        let bg = syncError != nil ? UIColor.systemRed.withAlphaComponent(0.85) : UIColor.black.withAlphaComponent(0.55)
        if statusLbl.backgroundColor != bg { statusLbl.backgroundColor = bg }
    }

    private func renderBubbles(_ places: [Placement]) {
        var seen = Set<String>()
        // 近者優先；重疊時遠者往上推
        var items: [(Placement, CGRect, CGFloat, BubbleView)] = []
        for p in places.sorted(by: { $0.distance < $1.distance }) {
            let b: BubbleView
            if let existing = bubbles[p.entity.id] { b = existing } else {
                b = BubbleView(); b.onTap = { [weak self] e in self?.openEntity(e) }; overlay.addSubview(b); bubbles[p.entity.id] = b
            }
            b.showDebug = showBoxes
            let size = b.configure(entity: p.entity, method: p.method, distance: p.distance, lod: 1)
            // 1 m → 1.2 倍、1 km → 0.85 倍（遠處仍清楚可讀）
            let sc = CGFloat(max(0.85, min(1.2, 1.2 - 0.12 * log10(max(1, p.distance)))))
            let w = size.width * sc, h = size.height * sc
            items.append((p, CGRect(x: p.point.x - w / 2, y: p.point.y - h, width: w, height: h), sc, b))
        }
        for i in 0..<items.count { for j in 0..<i where items[i].1.intersects(items[j].1.insetBy(dx: 4, dy: 2)) { items[i].1.origin.y = items[j].1.minY - items[i].1.height - 2 } }
        let topLimit: CGFloat = view.safeAreaInsets.top + 92
        for (p, r0, sc, b) in items {
            var r = r0; if r.minY < topLimit { r.origin.y = topLimit }
            r.origin.x = max(4, min(view.bounds.width - r.width - 4, r.origin.x))
            seen.insert(p.entity.id)
            b.alpha = p.method == .gps ? 0.92 : 1
            b.layer.zPosition = CGFloat(10000 - p.distance)
            b.transform = .identity
            b.bounds = CGRect(x: 0, y: 0, width: r.width / sc, height: r.height / sc)
            // 輕微平滑：消除抖動；大幅移動（換位置）時直接跳過去
            let target = CGPoint(x: r.midX, y: r.midY), prev = b.isHidden ? target : b.center
            let jump = hypot(target.x - prev.x, target.y - prev.y)
            b.center = jump > 90 ? target : CGPoint(x: prev.x + (target.x - prev.x) * 0.6, y: prev.y + (target.y - prev.y) * 0.6)
            b.transform = CGAffineTransform(scaleX: sc, y: sc)
            b.isHidden = false
        }
        for (k, v) in bubbles where !seen.contains(k) { v.isHidden = true }
    }

    private var nearKey = ""
    private func renderNear(_ list: [NearItem]) {
        // 距離以 2 m 為單位才重建，避免按鈕一直被重建而按不到
        let key = list.map { "\($0.entity.id):\(si($0.distance / 2)):\($0.source.prefix(4))" }.joined(separator: ",")
        guard key != nearKey else { return }; nearKey = key
        nearBar.arrangedSubviews.forEach { $0.removeFromSuperview() }
        nearScroll.isHidden = list.isEmpty; nearTitle.isHidden = list.isEmpty
        for n in list {
            let b = UIButton(type: .system)
            b.setTitle("\(n.entity.name.prefix(10))  \(n.entity.kind == "building" ? n.source : "約 \(max(1, si(n.distance.rounded())))m · \(n.source)")", for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 14, weight: .bold)
            b.setTitleColor(UIColor(white: 0.1, alpha: 1), for: .normal)
            b.backgroundColor = .white; b.layer.cornerRadius = 20; b.layer.borderWidth = 2; b.layer.borderColor = BubbleView.dotColor(n.entity).cgColor
            b.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
            let e = n.entity
            b.addAction(UIAction { [weak self] _ in self?.openEntity(e) }, for: .touchUpInside)
            nearBar.addArrangedSubview(b)
        }
    }
    private var edgeKey = ""
    private func renderEdges(_ list: [EdgeItem]) {
        let key = list.map { "\($0.entity.id)\($0.left)\(si($0.distance / 5))" }.joined()
        guard key != edgeKey else { return }; edgeKey = key
        [edgeLeft, edgeRight].forEach { s in s.arrangedSubviews.forEach { $0.removeFromSuperview() } }
        for (i, e) in list.sorted(by: { $0.distance < $1.distance }).enumerated() where i < 8 {
            let l = PaddingLabel(); l.font = .systemFont(ofSize: 12, weight: .semibold); l.textColor = .white
            l.backgroundColor = UIColor.black.withAlphaComponent(0.65); l.layer.cornerRadius = 12; l.clipsToBounds = true
            l.layer.borderColor = BubbleView.color(e.entity.kind).cgColor; l.layer.borderWidth = 1.5
            l.text = e.left ? "‹ \(e.entity.name.prefix(8)) \(si(e.distance))m" : "\(e.entity.name.prefix(8)) \(si(e.distance))m ›"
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
        menu.addAction(UIAction { _ in Perf.shared.tapT = CACurrentMediaTime() }, for: .menuActionTriggered)
        menu.menu = UIMenu(children: [
            UIAction(title: "信標模式（顯示定位碼）") { [weak self] _ in self?.openPanel("beacon") },
            UIAction(title: "建築、樓層與定位碼") { [weak self] _ in self?.openPanel("codes") },
            UIAction(title: "屏蔽區") { [weak self] _ in self?.openPanel("zones") },
            UIAction(title: "連線診斷") { [weak self] _ in self?.openPanel("diag") },
            UIAction(title: "偵錯：顯示人車偵測框與定位方式") { [weak self] _ in guard let s = self else { return }; s.showBoxes.toggle(); UserDefaults.standard.set(s.showBoxes, forKey: "ge.boxes"); s.bubbles.values.forEach { $0.removeFromSuperview() }; s.bubbles = [:] },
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
            // 手指一碰就有回饋（震動＋記錄時間），不必等放開
            b.addAction(UIAction { _ in Perf.shared.tapT = CACurrentMediaTime(); UISelectionFeedbackGenerator().selectionChanged() }, for: .touchDown)
            nav.addArrangedSubview(b)
            if p == "chats", let tl = b.titleLabel {
                // 新訊息提示：文字左上方綠色閃爍小點、右下方紅底白字則數
                msgDot.backgroundColor = UIColor(red: 0.13, green: 0.85, blue: 0.4, alpha: 1)
                msgDot.layer.cornerRadius = 4.5; msgDot.isHidden = true; msgDot.isUserInteractionEnabled = false
                msgBadge.backgroundColor = UIColor(red: 0.9, green: 0.16, blue: 0.16, alpha: 1)
                msgBadge.textColor = .white; msgBadge.font = .systemFont(ofSize: 11, weight: .bold); msgBadge.textAlignment = .center
                msgBadge.layer.cornerRadius = 9; msgBadge.clipsToBounds = true; msgBadge.isHidden = true; msgBadge.isUserInteractionEnabled = false
                [msgDot, msgBadge].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; b.addSubview($0) }
                NSLayoutConstraint.activate([
                    msgDot.widthAnchor.constraint(equalToConstant: 9), msgDot.heightAnchor.constraint(equalToConstant: 9),
                    msgDot.centerXAnchor.constraint(equalTo: tl.leadingAnchor, constant: -3), msgDot.centerYAnchor.constraint(equalTo: tl.topAnchor, constant: 1),
                    msgBadge.heightAnchor.constraint(equalToConstant: 18), msgBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
                    msgBadge.leadingAnchor.constraint(equalTo: tl.trailingAnchor, constant: -2), msgBadge.centerYAnchor.constraint(equalTo: tl.bottomAnchor, constant: 2),
                ])
            }
        }
        // SOS：觸碰立即出現擴散波紋與倒數，連續按住 3 秒啟動
        sosBtn.onFire = { [weak self] in self?.openPanel("sos", data: ["start": true]) }
        sosBtn.onTap = { [weak self] in
            guard let s = self else { return }
            if s.sos.active { s.openPanel("sos") } else { s.toast("緊急求救：請按住 SOS 連續 3 秒") }
        }

        nearTitle.text = "就在你附近（距離太近，GPS 無法判斷方向）"; nearTitle.font = .systemFont(ofSize: 12, weight: .bold); nearTitle.textColor = .white
        nearBar.axis = .horizontal; nearBar.spacing = 8
        nearScroll.addSubview(nearBar); nearScroll.showsHorizontalScrollIndicator = false; nearScroll.delaysContentTouches = false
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
            sosBtn.widthAnchor.constraint(equalToConstant: 70), sosBtn.heightAnchor.constraint(equalToConstant: 70),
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
    /// 連線診斷（顯示在網頁面板）
    private func nativeDiag() -> [String: Any] {
        func row(_ ok: Bool?, _ t: String, _ s: String = "") -> [String: Any] { ["ok": ok.map { $0 as Any } ?? NSNull(), "t": t, "s": s] }
        var rows: [[String: Any]] = []
        // 感知執行緒的狀態一次取出（避免跨執行緒同時讀寫）
        let pd: (detT: String, detS: String, methods: [String: PlaceMethod], loc: [Int: (s: String, conv: Bool)]) = perceptQ.sync {
            let dt = "人車偵測：\(detector.engine)"
            let ds = "每秒 \(String(format: "%.0f", detector.fps)) 次（依情況自動調整）· 每次 \(Int(detector.latencyMs)) ms · 目前畫面 \(detector.lastCount.person) 人、\(detector.lastCount.vehicle) 車 · 追蹤中 \(detector.tracks.count) 個" + (detector.error.map { " · \($0)" } ?? "")
            var lc: [Int: (s: String, conv: Bool)] = [:]
            for (ref, L) in locators {
                lc[ref] = (String(format: "聲波 %.2fm · 量測 %d 次 · 不確定 ±%.1fm · 移動基線 %.1fm", L.lastRange, L.ranges, L.spread, L.baseline) + (L.converged ? " · 已定位" : " · 定位中") + (L.boundTrack != nil ? " · 已對應畫面人物" : ""), L.converged)
            }
            return (dt, ds, fusion.lastMethod, lc)
        }
        let ns = MsgNotify.shared.status
        rows.append(row(ns == .authorized || ns == .provisional, ns == .authorized || ns == .provisional ? "訊息通知：已允許" : "訊息通知：未允許",
                        ns == .denied ? "收到訊息不會響鈴：請到 設定 → 黃金瞳 → 通知 → 開啟「允許通知」與「聲音」" : "收到訊息使用手機預設通知聲與震動"))
        let l = location.location
        rows.append(row(l != nil, l != nil ? "GPS 已定位（±\(Int(l!.horizontalAccuracy))m）" : "尚未取得 GPS", (l?.horizontalAccuracy ?? 99) > 20 ? "室內 GPS 誤差大，10 m 內改用 UWB／藍牙／影像判斷" : ""))
        rows.append(row(location.heading != nil, location.heading != nil ? "指南針正常" : "沒有方向資料", ""))
        let tr = arView.session.currentFrame?.camera.trackingState
        var trs = "初始化中"; if case .normal? = tr { trs = "正常" } else if case .limited? = tr { trs = "受限（請緩慢移動手機）" }
        rows.append(row(trs == "正常", "AR 空間追蹤：\(trs)", ""))
        rows.append(row(true, pd.detT, pd.detS))
        let th = ["正常", "微溫", "偏熱（已降低偵測頻率）", "過熱（已大幅降低偵測頻率）"][min(3, thermal.rawValue)]
        rows.append(row(thermal.rawValue < 2 ? true : nil, "手機溫度：\(th)", "LiDAR \(lidarOn ? "開啟（附近 8 m 內有人）" : lidarCapable ? "待命（附近沒人時關閉省電）" : "此機型沒有")"))
        rows.append(row(UWBManager.supported ? true : nil, UWBManager.supported ? "UWB：支援" + (UWBManager.supportsCamera ? "（含相機輔助 3D 定位）" : "") : "UWB：此機型沒有", uwb.permissionDenied ? "未允許「附近互動」：請到 設定 → 黃金瞳 開啟" : ""))
        rows.append(row(true, "藍牙信標：偵測到 \(ble.sightings.count) 支黃金瞳裝置", myEid != 0 ? "我的臨時 ID \(myEid)" : "尚未取得臨時 ID"))
        rows.append(row(syncError == nil ? true : false, syncError == nil ? "伺服器同步正常（後台版本 \(serverVersion.isEmpty ? "未知" : serverVersion)）" : "同步失敗：\(syncError!)", serverVersion.hasPrefix("1.0") ? "後台仍是舊版，請執行一鍵部署更新網站" : ""))
        var peers: [[String: Any]] = []
        for e in entities where e.movable {
            let gd = l.map { Geo.distance($0.coordinate.latitude, $0.coordinate.longitude, e.lat, e.lon) } ?? -1
            let bleS = e.bleEid.flatMap { ble.sightings[UInt32(truncatingIfNeeded: $0)] }
            let u = (e.platform == "ios" && e.uwb) ? uwb.describe(e.ref) : (nil, e.platform == "ios" ? "對方手機沒有 UWB" : e.platform == "android" ? "對方是 Android（iPhone↔Android 無 UWB 互通）" : "對方用網頁版")
            let m = pd.methods[e.id]?.rawValue ?? "附近列"
            var son = "聲波：未量測"
            if let L = pd.loc[e.ref] {
                son = L.s
            } else if let why = sonar.lastFail[e.ref] { son = "聲波失敗：\(why)" }
            // 對方手機回報的狀態：直接指出是哪一步沒開
            var capS = "對方狀態：未回報（對方需 1.5.2 版以上，且 App 開在雷達畫面）"
            if let c = peerCap[e.ref], Date().timeIntervalSince(c.t) < 12 {
                var kv: [String: String] = [:]
                for p in c.s.split(separator: ",") where p.count > 1 { kv[String(p.prefix(1))] = String(p.dropFirst()) }
                var parts = ["App \(kv["v"] ?? "?")"]
                parts.append(kv["m"] == "1" ? "麥克風 ✓" : "⚠︎ 麥克風未啟動（請對方到 設定 → 黃金瞳 允許麥克風）")
                if e.platform == "ios" { parts.append(kv["u"] == "1" ? "附近互動 ✓" : kv["u"] == "2" ? "此機型無 UWB" : "⚠︎ 未允許「附近互動」（請對方到 設定 → 黃金瞳 開啟）") }
                parts.append(kv["f"] == "1" ? "雷達畫面開啟中" : "⚠︎ 雷達畫面未開啟（在其他頁面或背景）")
                capS = "對方狀態：" + parts.joined(separator: " · ")
            }
            son += " · " + capS
            peers.append(row(u.0 == true || pd.loc[e.ref]?.conv == true ? true : (bleS != nil ? nil : false), "\(e.name)：目前以「\(m)」顯示",
                             "平台 \(e.platform) · GPS 距離 \(gd < 0 ? "?" : String(si(gd)))m · 藍牙 \(bleS.map { String(format: "%.1fm", $0.dist) } ?? "未偵測") · UWB \(u.1) · \(son)"))
        }
        let se = SonarEngine.shared
        rows.append(row(se.running ? true : false, se.running ? "聲波測距：運作中（取樣 \(Int(se.fs)) Hz）" : "聲波測距：未啟動",
                        se.error ?? "成功 \(sonar.stats.ok) 次 · 失敗 \(sonar.stats.fail) 次 · 替別人回應 \(sonar.stats.served) 次 · 背景執行 \(Config.bgAllowed ? "允許" : "不允許")"))
        rows.append(row(push.connected ? true : (push.unavailable ? nil : false), push.connected ? "即時推播：已連線（有人移動會立即更新）" : push.unavailable ? "即時推播：這台伺服器不支援（共享主機），改用每 1–2 秒同步" : "即時推播：連線中…", ""))
        return ["rows": rows, "peers": peers, "net": NetStats.shared.dict, "app_ver": Config.version, "perf": Perf.shared.rows()]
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
        guard presentedViewController == nil, panelHost.superview != nil else { return }
        if panelOpen {
            // 面板已開著：直接切換內容（例如從附近清單點另一個人）
            if p == panelName && p != "entity" && p != "sosd" && p != "building" { return }
        }
        if CACurrentMediaTime() - Perf.shared.tapT > 1 { Perf.shared.tapT = CACurrentMediaTime() }
        Perf.shared.section = "開啟面板"; defer { Perf.shared.section = "閒置" }
        var d = data
        d["entities"] = entities.map { $0.raw }
        if !lastSync.isEmpty { d["sync"] = ["place": lastSync["place"] ?? NSNull(), "drive_lock": lastSync["drive_lock"] ?? false] }
        if p == "diag" { d["native"] = nativeDiag() }
        if let me = lastSync["me"] { d["me"] = me }
        d["show_nearby"] = showNearby
        showPanel(p, data: d)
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

/// 安全轉整數：NaN／無限大不會讓 App 閃退
func si(_ d: Double) -> Int { d.isFinite ? Int(max(-9e15, min(9e15, d))) : 0 }
