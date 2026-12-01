// 黃金瞳 Android：多來源融合——決定每個人／車／裝置的氣泡放在畫面哪裡
// 優先順序：① UWB 距離＋方向 ② 步態比對綁定人物框 ③ 單一候選規則 ④ GPS 方位（遠距）；近距離無法判定方向時放進「附近」列，絕不亂貼
package app.goldeneyes.radar

import android.graphics.PointF
import android.location.Location
import kotlin.math.*

enum class PlaceMethod(val label: String, val verified: Boolean) {
    UWB("UWB 測向", true), GAIT("步態比對", true), SINGLE("近距推定", false), GPS("GPS", false)
}
data class Placement(val entity: Entity, val point: PointF, val distance: Double, val method: PlaceMethod)
data class NearItem(val entity: Entity, val distance: Double, val source: String)
data class EdgeItem(val entity: Entity, val distance: Double, val left: Boolean)

class FusionEngine {
    private val evidence = HashMap<Int, HashMap<Int, Pair<Double, Int>>>()
    private val usedMotionT = HashMap<Int, Double>()
    var gaitBind: Map<Int, Int> = emptyMap(); private set
    var singleBind: Map<Int, Int> = emptyMap(); private set
    var serverOffsetMs = 0.0

    /** 每秒一次：累積步態證據並決定綁定 */
    fun evaluate(entities: List<Entity>, det: PersonDetector, ble: Map<Int, BleSighting>, uwb: Map<Int, UwbReading>, myLoc: Location?) {
        val tracks = det.tracks
        for (m in evidence.values) m.keys.retainAll(tracks.keys)
        val cands = ArrayList<Pair<Entity, Double?>>()
        val now = System.currentTimeMillis()
        for (e in entities) {
            if (!e.movable) continue
            var dist: Double? = null
            val r = uwb[e.ref]; val b = e.bleEid?.let { ble[it] }
            if (r?.distance != null && now - r.t < 2000) dist = r.distance
            else if (b != null) dist = b.dist
            else if (myLoc != null) { if (Geo.distance(myLoc.latitude, myLoc.longitude, e.lat, e.lon) >= 40) continue }
            cands += e to dist
            val acc = e.motion; val mt = e.motionT
            if (acc == null || acc.size != Gait.N || mt == null || usedMotionT[e.ref] == mt) continue
            usedMotionT[e.ref] = mt
            val endLocal = mt - serverOffsetMs
            for ((tid, tr) in tracks) {
                if (dist != null && tr.depth > 0 && abs(tr.depth - dist) > max(3.0, 0.8 * dist)) continue
                val y = PersonDetector.resample(det.histOf(tr), endLocal) ?: continue
                val s = Gait.score(acc, y) ?: continue
                val m = evidence.getOrPut(e.ref) { HashMap() }
                val o = m[tid] ?: (0.0 to 0)
                m[tid] = (o.first + s) to (o.second + 1)
            }
        }
        // 決策：平均分數 > 0.45、領先次佳 0.15、至少 2 個時間窗（模擬驗證錯綁率 0）
        data class R(val ref: Int, val tid: Int, val s: Double, val margin: Double)
        val ranked = evidence.mapNotNull { (ref, m) ->
            val avg = m.filter { it.value.second >= 2 }.map { it.key to it.value.first / it.value.second }.sortedByDescending { it.second }
            val b = avg.firstOrNull() ?: return@mapNotNull null
            R(ref, b.first, b.second, b.second - (if (avg.size > 1) avg[1].second else -1.0))
        }.sortedByDescending { it.s }
        val taken = HashSet<Int>(); val nb = HashMap<Int, Int>()
        for (r in ranked) if (r.s > 0.45 && r.margin > 0.15 && r.tid !in taken) { nb[r.ref] = r.tid; taken += r.tid }
        gaitBind = nb
        val close = cands.filter { (it.second ?: 99.0) < 6 && nb[it.first.ref] == null }
        val closeTracks = tracks.values.filter { it.depth > 0 && it.depth < 7 && it.id !in taken }
        singleBind = if (close.size == 1 && closeTracks.size == 1) mapOf(close[0].first.ref to closeTracks[0].id) else emptyMap()
    }

    /** 每幀：算出畫面位置。rot = 裝置→世界(東北上) 旋轉矩陣；f = 畫面焦距（像素） */
    fun place(entities: List<Entity>, w: Int, h: Int, f: Double, rot: FloatArray?, tracks: Map<Int, PersonTrack>,
              uwb: Map<Int, UwbReading>, ble: Map<Int, BleSighting>, myLoc: Location?, flipAz: Boolean): Triple<List<Placement>, List<NearItem>, List<EdgeItem>> {
        val out = ArrayList<Placement>(); val near = ArrayList<NearItem>(); val edges = ArrayList<EdgeItem>()
        val claimed = HashSet<Int>()
        val now = System.currentTimeMillis()

        fun projectDevice(dx: Double, dy: Double, dz: Double, e: Entity, d: Double, m: PlaceMethod, snap: Boolean) {
            if (-dz < 0.05 * sqrt(dx * dx + dy * dy + dz * dz)) { edges += EdgeItem(e, d, dx < 0); return }
            var x = (w / 2.0 + f * dx / -dz).toFloat(); var y = (h / 2.0 - f * dy / -dz).toFloat()
            if (x < -30 || x > w + 30) { edges += EdgeItem(e, d, x < 0); return }
            if (snap) {
                tracks.values.firstOrNull { it.id !in claimed && x > it.rect.left - 24 && x < it.rect.right + 24 && y > it.rect.top - it.rect.height() * 0.5f && y < it.rect.bottom }?.let {
                    claimed += it.id; x = it.rect.centerX(); y = it.rect.top - 6
                }
            }
            out += Placement(e, PointF(x, y), d, m)
        }
        fun projectWorld(east: Double, north: Double, up: Double, e: Entity, d: Double, m: PlaceMethod) {
            val r = rot ?: return
            val dx = r[0] * east + r[3] * north + r[6] * up
            val dy = r[1] * east + r[4] * north + r[7] * up
            val dz = r[2] * east + r[5] * north + r[8] * up
            projectDevice(dx, dy, dz, e, d, m, false)
        }

        for (e in entities) {
            val gd = myLoc?.let { Geo.distance(it.latitude, it.longitude, e.lat, e.lon) } ?: 999.0
            // ① UWB：距離＋到達角（以手機背面為前方）
            val r = uwb[e.ref]
            if (r != null && now - r.t < 1500 && r.distance != null) {
                val az = r.azimuth; val el = r.elevation ?: 0.0
                if (az != null) {
                    val a = Math.toRadians(if (flipAz) -az else az); val b = Math.toRadians(el); val d = r.distance!!
                    projectDevice(sin(a) * cos(b) * d, sin(b) * d + 0.35, -cos(a) * cos(b) * d, e, d, PlaceMethod.UWB, true); continue
                }
                near += NearItem(e, r.distance!!, "UWB 距離"); continue
            }
            // ② ③ 綁定到人物框
            val tid = gaitBind[e.ref] ?: singleBind[e.ref]
            val tr = tid?.let { tracks[it] }
            if (tr != null && tr.id !in claimed) {
                claimed += tr.id
                out += Placement(e, PointF(tr.rect.centerX(), tr.rect.top - 6), if (tr.depth > 0) tr.depth else gd,
                    if (gaitBind[e.ref] != null) PlaceMethod.GAIT else PlaceMethod.SINGLE); continue
            }
            // ④ GPS
            val b1 = e.bleEid?.let { ble[it] }
            val sigma = hypot((myLoc?.accuracy ?: 20f).toDouble(), e.acc)
            if (e.movable || e.kind == "sos") {
                if (b1 != null && b1.dist < 12) { near += NearItem(e, b1.dist, "藍牙"); continue }
                if (gd < max(10.0, 0.8 * sigma)) { near += NearItem(e, gd, "GPS"); continue }
            }
            if (e.kind == "building" && gd < e.raw.optInt("radius_m", 40) + 20) { near += NearItem(e, gd, "你在建築內"); continue }
            val loc = myLoc ?: continue
            val br = Math.toRadians(Geo.bearing(loc.latitude, loc.longitude, e.lat, e.lon))
            val dd = min(gd, 80.0)
            val hgt = when (e.kind) { "merchant" -> 2.5; "building" -> 8.0; else -> 0.8 } * dd / max(gd, 1.0)
            projectWorld(sin(br) * dd, cos(br) * dd, hgt, e, gd, PlaceMethod.GPS)
        }
        return Triple(out, near, edges)
    }
}
