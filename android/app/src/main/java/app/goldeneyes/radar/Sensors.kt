// 黃金瞳 Android：GPS、相機朝向（方位／仰角）、動作特徵、藍牙 BLE 信標
package app.goldeneyes.radar

import android.annotation.SuppressLint
import android.bluetooth.BluetoothManager
import android.bluetooth.le.*
import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Looper
import android.os.ParcelUuid
import java.nio.ByteBuffer
import java.util.UUID
import kotlin.math.*

class LocationSvc(ctx: Context) : LocationListener {
    private val lm = ctx.getSystemService(Context.LOCATION_SERVICE) as LocationManager
    var location: Location? = null; private set
    @SuppressLint("MissingPermission")
    fun start() {
        for (p in listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER)) {
            try { if (lm.isProviderEnabled(p)) lm.requestLocationUpdates(p, 1000L, 0f, this, Looper.getMainLooper()) } catch (_: Exception) {}
        }
        try { location = lm.getLastKnownLocation(LocationManager.GPS_PROVIDER) ?: lm.getLastKnownLocation(LocationManager.NETWORK_PROVIDER) } catch (_: SecurityException) {}
    }
    fun stop() = lm.removeUpdates(this)
    override fun onLocationChanged(l: Location) {
        val cur = location
        // GPS 優先；網路定位只在沒有較準的 GPS 或 GPS 過舊時採用
        if (cur == null || l.provider == LocationManager.GPS_PROVIDER || l.accuracy < cur.accuracy || l.time - cur.time > 10000) location = l
    }
    @Deprecated("Deprecated in Java") override fun onStatusChanged(p: String?, s: Int, e: android.os.Bundle?) {}
    override fun onProviderEnabled(p: String) {}
    override fun onProviderDisabled(p: String) {}
}

/** 相機（手機背面）朝向的方位角與仰角 */
class OrientationSvc(ctx: Context) : SensorEventListener {
    private val sm = ctx.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    var heading: Double? = null; private set     // 真北（近似磁北）方位
    var pitch = 0.0; private set                   // 相機仰角（度）：水平 = 0
    /** 平滑後的旋轉矩陣（裝置座標 → 世界 東/北/上），供投影使用 */
    @Volatile var rot: FloatArray? = null; private set
    private var sx = 0.0; private var cx = 0.0; private var init = false
    fun start() { sm.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)?.let { sm.registerListener(this, it, SensorManager.SENSOR_DELAY_GAME) } }
    fun stop() = sm.unregisterListener(this)
    override fun onSensorChanged(e: SensorEvent) {
        val r = FloatArray(9); SensorManager.getRotationMatrixFromVector(r, e.values)
        val prev = rot
        rot = if (prev == null) r else FloatArray(9) { prev[it] * 0.7f + r[it] * 0.3f }
        // 相機方向 = 裝置 -Z 軸在世界座標（東、北、上）中的向量
        val ex = -r[2].toDouble(); val ny = -r[5].toDouble(); val uz = -r[8].toDouble()
        val h = Math.toDegrees(atan2(ex, ny))
        val s = sin(Math.toRadians(h)); val c = cos(Math.toRadians(h))
        if (!init) { sx = s; cx = c; init = true } else { sx = 0.85 * sx + 0.15 * s; cx = 0.85 * cx + 0.15 * c }
        heading = (Math.toDegrees(atan2(sx, cx)) + 360) % 360
        pitch = 0.85 * pitch + 0.15 * Math.toDegrees(asin(uz.coerceIn(-1.0, 1.0)))
    }
    override fun onAccuracyChanged(s: Sensor?, a: Int) {}
}

/** 垂直加速度 10 Hz、最近 4 秒（供別人比對走路節奏） */
class MotionSvc(ctx: Context) : SensorEventListener {
    private val sm = ctx.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private val grav = FloatArray(3) { if (it == 2) 9.81f else 0f }
    private val buf = ArrayDeque<Double>()
    private var acc = 0.0; private var cnt = 0
    var lastT = 0.0; private set
    fun start() {
        sm.getDefaultSensor(Sensor.TYPE_GRAVITY)?.let { sm.registerListener(this, it, 20000) }
        sm.getDefaultSensor(Sensor.TYPE_LINEAR_ACCELERATION)?.let { sm.registerListener(this, it, 20000) }
    }
    fun stop() = sm.unregisterListener(this)
    override fun onSensorChanged(e: SensorEvent) {
        if (e.sensor.type == Sensor.TYPE_GRAVITY) { e.values.copyInto(grav); return }
        val g = sqrt(grav[0] * grav[0] + grav[1] * grav[1] + grav[2] * grav[2]).toDouble().coerceAtLeast(0.1)
        val up = (e.values[0] * grav[0] + e.values[1] * grav[1] + e.values[2] * grav[2]) / g   // 重力方向向上為正
        acc += up; cnt++
        if (cnt >= 5) {
            buf.addLast(acc / cnt); acc = 0.0; cnt = 0
            while (buf.size > 40) buf.removeFirst()
            lastT = System.currentTimeMillis().toDouble()
        }
    }
    override fun onAccuracyChanged(s: Sensor?, a: Int) {}
    /** 步行速度（m/s）：最近 4 秒步數 × 0.7 m */
    val walkSpeed: Double get() {
        val b = buf.toList(); if (b.size < 20) return 0.0
        val m = b.average(); var steps = 0; var above = false
        for (v in b) { val x = v - m; if (!above && x > 0.9) { steps++; above = true } else if (above && x < 0) above = false }
        val rate = steps / (b.size / 10.0)
        return if (rate in 0.8..3.5) rate * 0.7 else 0.0
    }
    val encoded: String? get() = if (buf.size == 40) buf.joinToString(",") { (it * 10).roundToInt().coerceIn(-99, 99).toString() } else null
}

data class BleSighting(var rssi: Double, var dist: Double, var t: Long, var sos: Boolean)

/** 藍牙 BLE：Service Data = [版本 1][旗標 bit0=SOS][臨時 ID 4 bytes]；另外廣播 iOS 相容的 UUID 格式 */
class BleSvc(ctx: Context) {
    companion object {
        val SERVICE: ParcelUuid = ParcelUuid(UUID.fromString("47450000-0000-1000-8000-474F4C44454E"))
        const val SUFFIX = "-0000-1000-8000-474F4C44454E"
        fun iosUuid(eid: Int) = ParcelUuid(UUID.fromString(String.format("%08X", eid) + SUFFIX))
        val SOS_UUID: ParcelUuid = ParcelUuid(UUID.fromString("47455353$SUFFIX"))
    }
    private val bt = (ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter
    private var adv: BluetoothLeAdvertiser? = null
    private var scanner: BluetoothLeScanner? = null
    var eid = 0; private set
    var sos = false; private set
    val sightings = HashMap<Int, BleSighting>()
    var txAt1m = -59.0; var n = 2.7
    private val advCb = object : AdvertiseCallback() {}
    private val scanCb = object : ScanCallback() {
        override fun onScanResult(type: Int, r: ScanResult) { Perf.count("藍牙事件"); handle(r) }
        override fun onBatchScanResults(results: MutableList<ScanResult>) { Perf.count("藍牙事件", results.size); results.forEach { handle(it) } }
    }
    private fun handle(r: ScanResult) {
        val rec = r.scanRecord ?: return
        var id: Int? = null; var isSos = false
        rec.getServiceData(SERVICE)?.let { d -> if (d.size >= 6 && d[0].toInt() == 1) { id = ByteBuffer.wrap(d, 2, 4).int; isSos = (d[1].toInt() and 1) == 1 } }
        if (id == null) rec.serviceUuids?.forEach { u ->       // iPhone 的格式：ID 在 UUID 前 8 碼
            val s = u.uuid.toString().uppercase()
            if (s.endsWith(SUFFIX) && !s.startsWith("47455353") && !s.startsWith("47450000")) id = s.substring(0, 8).toLongOrNull(16)?.toInt()
            if (s.startsWith("47455353")) isSos = true
        }
        val e = id ?: return
        if (e == eid) return
        val f = sightings[e]?.let { 0.7 * it.rssi + 0.3 * r.rssi } ?: r.rssi.toDouble()
        sightings[e] = BleSighting(f, 10.0.pow((txAt1m - f) / (10 * n)), System.currentTimeMillis(), isSos)
    }
    @SuppressLint("MissingPermission")
    fun start() {
        try {
            scanner = bt?.bluetoothLeScanner
            // v1.5.4：支援批次的手機每 0.25 秒整批回報一次（周圍藍牙裝置很多時，不再每筆都打擾主執行緒）
            // v1.5.7 省電：附近沒有黃金瞳用戶時用「平衡」掃描模式
            val b = ScanSettings.Builder().setScanMode(if (fast) ScanSettings.SCAN_MODE_LOW_LATENCY else ScanSettings.SCAN_MODE_BALANCED)
            if (bt?.isOffloadedScanBatchingSupported == true) b.setReportDelay(250)
            scanner?.startScan(null, b.build(), scanCb)
        } catch (_: Exception) {}
    }
    @SuppressLint("MissingPermission")
    fun setEid(id: Int, sosOn: Boolean) {
        eid = id; sos = sosOn
        try {
            adv = bt?.bluetoothLeAdvertiser ?: return
            adv?.stopAdvertising(advCb)
            if (id == 0) return
            val settings = AdvertiseSettings.Builder()
                .setAdvertiseMode(if (sosOn) AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY else AdvertiseSettings.ADVERTISE_MODE_BALANCED)
                .setTxPowerLevel(if (sosOn) AdvertiseSettings.ADVERTISE_TX_POWER_HIGH else AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
                .setConnectable(false).build()
            val payload = ByteBuffer.allocate(6).put(1.toByte()).put((if (sosOn) 1 else 0).toByte()).putInt(id).array()
            val data = AdvertiseData.Builder().setIncludeDeviceName(false).addServiceData(SERVICE, payload).build()
            // 掃描回應：iPhone 相容格式（ID 編在 UUID 內），讓 iOS 也能辨識 Android 裝置
            val resp = AdvertiseData.Builder().setIncludeDeviceName(false).addServiceUuid(if (sosOn) SOS_UUID else iosUuid(id)).build()   // 31 bytes 只放得下一個 128-bit UUID
            adv?.startAdvertising(settings, data, resp, advCb)
        } catch (_: Exception) {}
    }
    @SuppressLint("MissingPermission")
    fun stop() { try { scanner?.stopScan(scanCb); adv?.stopAdvertising(advCb) } catch (_: Exception) {} }
    private var fast = true
    /** 附近有黃金瞳用戶 → 低延遲掃描；沒有 → 平衡掃描（省電） */
    @SuppressLint("MissingPermission")
    fun setFast(f: Boolean) {
        if (f == fast) return
        fast = f
        try { scanner?.stopScan(scanCb) } catch (_: Exception) {}
        start()
    }
    /** 背景時只保留身分廣播（讓別人認得你），停止掃描以省電 */
    @SuppressLint("MissingPermission")
    fun stopScan() { try { scanner?.stopScan(scanCb) } catch (_: Exception) {} }
    fun prune() { val now = System.currentTimeMillis(); sightings.entries.removeAll { now - it.value.t > 10000 } }
}
