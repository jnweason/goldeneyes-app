// 黃金瞳 iOS：GPS / 指南針 / 動作感測 / 藍牙信標
import Foundation
import CoreLocation
import CoreMotion
import CoreBluetooth

// MARK: - GPS 與指南針
final class LocationService: NSObject, CLLocationManagerDelegate {
    private let lm = CLLocationManager()
    private(set) var location: CLLocation?
    private(set) var heading: Double?      // 真北方位（度）
    var onUpdate: (() -> Void)?

    override init() {
        super.init()
        lm.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyBest
        lm.distanceFilter = kCLDistanceFilterNone
        lm.headingOrientation = .portrait
    }
    func start() {
        lm.requestWhenInUseAuthorization()
        lm.startUpdatingLocation()
        if CLLocationManager.headingAvailable() { lm.startUpdatingHeading() }
    }
    /// 背景執行（使用者允許時）：螢幕關閉或切到其他 App 仍持續定位，讓附近的人能辨識你
    /// v1.5.7 省電：背景時降為 10 m 精度、移動 5 m 才更新（前景恢復最高精度）
    func lowPower(_ on: Bool) {
        lm.desiredAccuracy = on ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyBest
        lm.distanceFilter = on ? 5 : kCLDistanceFilterNone
    }
    func keepAlive(_ on: Bool) {
        lm.allowsBackgroundLocationUpdates = on
        lm.pausesLocationUpdatesAutomatically = !on
        lm.showsBackgroundLocationIndicator = on
    }
    /// 緊急求救時：背景持續定位（讓 App 在背景仍能送出求救心跳）
    func setBackground(_ on: Bool) {
        if on { lm.requestAlwaysAuthorization() }
        lm.allowsBackgroundLocationUpdates = on
        lm.pausesLocationUpdatesAutomatically = !on
        lm.showsBackgroundLocationIndicator = on
    }
    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        if let l = locs.last, l.horizontalAccuracy >= 0 { location = l; onUpdate?() }
    }
    func locationManager(_ m: CLLocationManager, didUpdateHeading h: CLHeading) {
        if h.headingAccuracy >= 0 { heading = h.trueHeading >= 0 ? h.trueHeading : h.magneticHeading }
    }
    func locationManagerShouldDisplayHeadingCalibration(_ m: CLLocationManager) -> Bool { true }
}

// MARK: - 動作特徵：垂直加速度 10 Hz、最近 4 秒（供別人比對走路節奏）
final class MotionService {
    private let mm = CMMotionManager()
    private var buf: [Double] = []
    private var acc = 0.0, cnt = 0
    private(set) var lastT: Double = 0          // 本機時間（毫秒）
    func start() {
        guard mm.isDeviceMotionAvailable else { return }
        mm.deviceMotionUpdateInterval = 1.0 / 50.0
        mm.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let self, let m else { return }
            let g = m.gravity, u = m.userAcceleration
            // 使用者加速度投影到重力方向，取「向上」為正，單位 m/s²
            let up = -(u.x * g.x + u.y * g.y + u.z * g.z) * 9.81
            self.acc += up; self.cnt += 1
            if self.cnt >= 5 {                       // 50 Hz → 10 Hz
                self.buf.append(self.acc / Double(self.cnt)); self.acc = 0; self.cnt = 0
                if self.buf.count > 40 { self.buf.removeFirst(self.buf.count - 40) }
                self.lastT = Date().timeIntervalSince1970 * 1000
            }
        }
    }
    /// 步行速度估計（m/s）：最近 4 秒的步數 × 步長 0.7 m（給附近的人預測你的移動）
    var walkSpeed: Double {
        guard buf.count >= 20 else { return 0 }
        let m = buf.reduce(0, +) / Double(buf.count)
        var steps = 0, above = false
        for v in buf { let x = v - m; if !above && x > 0.9 { steps += 1; above = true } else if above && x < 0 { above = false } }
        let sec = Double(buf.count) / 10
        let rate = Double(steps) / sec
        return rate >= 0.8 && rate <= 3.5 ? rate * 0.7 : 0
    }
    /// 上傳格式：40 個整數（×10），以逗號分隔
    var encoded: String? {
        guard buf.count == 40 else { return nil }
        return buf.map { String(Int(max(-99, min(99, ($0 * 10).rounded())))) }.joined(separator: ",")
    }
}

// MARK: - 藍牙 BLE 身分信標
/// 臨時 ID 編碼在 Service UUID 的前 32 bit（iOS 背景廣播只保留 UUID，無法帶資料）
enum GEUUID {
    static let suffix = "-0000-1000-8000-474F4C44454E"
    static let sos = CBUUID(string: "47455353" + suffix)
    static func make(_ eid: UInt32) -> CBUUID { CBUUID(string: String(format: "%08X", eid) + suffix) }
    static func parse(_ u: CBUUID) -> UInt32? {
        let s = u.uuidString.uppercased()
        guard s.count == 36, s.hasSuffix(suffix) else { return nil }
        return UInt32(s.prefix(8), radix: 16)
    }
}

struct BLESighting { var rssi: Double; var dist: Double; var t: Date; var sos: Bool }

/// v1.5.4：藍牙全部在獨立執行緒處理。
/// 掃描會收到周圍所有藍牙裝置（耳機、手錶、其他手機）每秒上百筆廣播；以前都交給主執行緒，造成按鈕卡頓。
/// 現在：背景執行緒過濾＋平滑，每 0.2 秒才把整理好的「黃金瞳裝置清單」交給畫面一次。
final class BLEService: NSObject, CBPeripheralManagerDelegate, CBCentralManagerDelegate {
    private let q = DispatchQueue(label: "ge.ble", qos: .utility)
    private var peripheral: CBPeripheralManager!
    private var central: CBCentralManager!
    private(set) var eid: UInt32 = 0          // 只在 q 上寫
    private(set) var sosActive = false
    /// 主執行緒讀取用（每 0.2 秒更新一次）
    private(set) var sightings: [UInt32: BLESighting] = [:]
    private var work: [UInt32: BLESighting] = [:]       // 只在 q 上使用
    private var timer: DispatchSourceTimer?
    private var dirty = false
    var txPowerAt1m = -59.0, pathLossN = 2.7

    override init() {
        super.init()
        peripheral = CBPeripheralManager(delegate: self, queue: q)
        central = CBCentralManager(delegate: self, queue: q)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.2, repeating: 0.2, leeway: .milliseconds(30))
        t.setEventHandler { [weak self] in
            guard let self, self.dirty else { return }
            self.dirty = false
            let now = Date()
            self.work = self.work.filter { now.timeIntervalSince($0.value.t) < 10 }
            let snap = self.work
            DispatchQueue.main.async { self.sightings = snap }
        }
        t.resume(); timer = t
    }
    func setEid(_ id: UInt32, sos: Bool) { q.async { self.eid = id; self.sosActive = sos; self.restart() } }
    private func restart() {
        guard peripheral.state == .poweredOn else { return }
        peripheral.stopAdvertising()
        var uuids: [CBUUID] = []
        if eid != 0 { uuids.append(GEUUID.make(eid)) }
        if sosActive { uuids.append(GEUUID.sos) }
        if !uuids.isEmpty { peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: uuids]) }
    }
    func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) { restart() }
    func centralManagerDidUpdateState(_ c: CBCentralManager) { if c.state == .poweredOn { rescan() } }
    /// v1.5.5：指定掃描附近黃金瞳用戶的識別碼。
    /// iPhone 的 App 在背景（放口袋、使用其他 App）時，藍牙識別碼只放在「溢出區」，
    /// 只有「指名掃描」才看得到；所以依同步取得的附近用戶清單指名掃描，背景中的手機也能被偵測到。
    private var watch: Set<UInt32> = []
    func setWatch(_ ids: Set<UInt32>) {
        q.async {
            guard ids != self.watch else { return }
            self.watch = ids
            self.rescan()
        }
    }
    private func rescan() {
        guard central.state == .poweredOn else { return }
        central.stopScan()
        // 指名清單＋求救＋Android 服務碼；清單為空時掃描全部
        let list: [CBUUID]? = watch.isEmpty ? nil : watch.map { GEUUID.make($0) } + [GEUUID.sos, CBUUID(string: "47450000" + GEUUID.suffix)]
        // v1.5.7 省電：附近沒有黃金瞳用戶時不需要連續訊號強度，不重複回報（耗電與 CPU 大幅降低）
        central.scanForPeripherals(withServices: list, options: [CBCentralManagerScanOptionAllowDuplicatesKey: !watch.isEmpty])
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi RSSI: NSNumber) {
        Perf.shared.count("藍牙事件")
        let r = RSSI.doubleValue; guard r < 0 else { return }
        var uuids = ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        uuids += ad[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? []
        guard !uuids.isEmpty else { return }
        let hasSos = uuids.contains(GEUUID.sos)
        for u in uuids where u != GEUUID.sos {
            guard let id = GEUUID.parse(u), id != eid else { continue }
            let f = work[id].map { 0.7 * $0.rssi + 0.3 * r } ?? r       // RSSI 平滑
            work[id] = BLESighting(rssi: f, dist: pow(10, (txPowerAt1m - f) / (10 * pathLossN)), t: Date(), sos: hasSos)
            dirty = true
        }
    }
    /// 清除 10 秒沒收到的裝置（背景執行緒自動處理；保留此函式相容舊呼叫）
    func prune() { q.async { self.dirty = true } }
}
