// 黃金瞳 Android：GE-Lock 多來源融合定位（與 iOS 同一套規則）
// ① UWB 距離＋方向 ② UWB 距離＋影像 ③ 步態比對 ④ 影像鎖定（GPS 誤差錐內、距離吻合的唯一人／車框）
// ⑤ 近距推定 ⑥ GPS 方位投影（平滑）；無法確定方向時放到「附近」列，絕不貼錯人
package app.goldeneyes.radar

import android.graphics.PointF
import android.location.Location
import kotlin.math.*

enum class PlaceMethod(val label: String, val verified: Boolean) {
    UWB("UWB 測向", true), UWB_VISION("UWB＋影像", true), SONAR("聲波定位", true), GAIT("步態比對", true), VISION("影像鎖定", false), SINGLE("近距推定", false), GPS("GPS", false)
}
data class Placement(val entity: Entity, val point: PointF, val distance: Double, val method: PlaceMethod)
data class NearItem(val entity: Entity, val distance: Double, val source: String)
data class EdgeItem(val entity: Entity, val distance: Double, val left: Boolean)

class FusionEngine {
    private val evidence = HashMap<Int, HashMap<Int, Pair<Double, Int>>>()
    private val usedMotionT = HashMap<Int, Double>()
    var gaitBind: Map<Int, Int> = emptyMap(); private set
    var singleBind: Map<Int, Int> = emptyMap(); private set
    private val lockBind = HashMap<String, Pair<Int, Long>>()
    private val sonarBind = HashMap<Int, Pair<Int, Long>>()
    private val nearBind = HashMap<String, Pair<Int, Long>>()
    private val smooth = HashMap<String, Triple<Double, Double, Long>>()
    val lastMethod = java.util.concurrent.ConcurrentHashMap<String, String>()   // 背景感知執行緒寫、主執行緒讀
    var serverOffsetMs = 0.0

    private fun cls(e: Entity) = if (e.kind == "vehicle") "vehicle" else "person"

    private fun smoothed(e: Entity): Pair<Double, Double> {
        val now = System.currentTimeMillis()
        // 移動推算：用對方回報的速度與方向推算兩次更新之間的位置（最多 4 秒）
        var lat = e.lat; var lon = e.lon
        val hd = e.heading
        if (e.speed > 0.6 && hd != null) {
            val m = e.speed * min(4.0, e.age + (now - e.recvAt) / 1000.0)
            lat += m * cos(Math.toRadians(hd)) / 111320
            lon += m * sin(Math.toRadians(hd)) / (111320 * max(0.2, cos(Math.toRadians(lat))))
        }
        val s = smooth[e.id]
        if (s == null || now - s.third > 10000) { smooth[e.id] = Triple(lat, lon, now); return lat to lon }
        val a = if (Geo.distance(s.first, s.second, lat, lon) > 25) 1.0 else if (e.speed > 0.6) 0.5 else 0.25
        val n = Triple(s.first + (lat - s.first) * a, s.second + (lon - s.second) * a, now)
        smooth[e.id] = n; return n.first to n.second
    }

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
                if (tr.cls != cls(e)) continue
                if (dist != null && tr.depth > 0 && abs(tr.depth - dist) > max(3.0, 0.8 * dist)) continue
                val y = PersonDetector.resample(det.histOf(tr), endLocal) ?: continue
                val s = Gait.score(acc, y) ?: continue
                val m = evidence.getOrPut(e.ref) { HashMap() }
                val o = m[tid] ?: (0.0 to 0)
                m[tid] = (o.first + s) to (o.second + 1)
            }
        }
        data class R(val ref: Int, val tid: Int, val s: Double, val margin: Double)
        val ranked = evidence.mapNotNull { (ref, m) ->
            val avg = m.filter { it.value.second >= 2 }.map { it.key to it.value.first / it.value.second }.sortedByDescending { it.second }
            val b = avg.firstOrNull() ?: return@mapNotNull null
            R(ref, b.first, b.second, b.second - (if (avg.size > 1) avg[1].second else -1.0))
        }.sortedByDescending { it.s }
        val taken = HashSet<Int>(); val nb = HashMap<Int, Int>()
        for (r in ranked) if (r.s > 0.45 && r.margin > 0.15 && r.tid !in taken) { nb[r.ref] = r.tid; taken += r.tid }
        gaitBind = nb
        val close = cands.filter { (it.second ?: 99.0) < 7 && nb[it.first.ref] == null }
        val closeTracks = tracks.values.filter { it.cls == "person" && it.depth > 0 && it.depth < 8 && it.id !in taken }
        singleBind = if (close.size == 1 && closeTracks.size == 1) mapOf(close[0].first.ref to closeTracks[0].id) else emptyMap()
    }

    /** 每幀：算出畫面位置。rot = 裝置→世界(東北上) 旋轉矩陣；f = 畫面焦距（像素） */
    fun place(entities: List<Entity>, w: Int, h: Int, f: Double, rot: FloatArray?, tracks: Map<Int, PersonTrack>,
              uwb: Map<Int, UwbReading>, ble: Map<Int, BleSighting>, myLoc: Location?, flipAz: Boolean,
              sonar: Map<Int, Pair<Double, Long>> = emptyMap()): Triple<List<Placement>, List<NearItem>, List<EdgeItem>> {
        val out = ArrayList<Placement>(); val near = ArrayList<NearItem>(); val edges = ArrayList<EdgeItem>()
        val claimed = HashSet<Int>()
        val now = System.currentTimeMillis()

        fun head(t: PersonTrack) = PointF(t.rect.centerX(), t.rect.top - 4)
        fun put(e: Entity, p: PointF, d: Double, m: PlaceMethod) { out += Placement(e, p, d, m); lastMethod[e.id] = m.label }
        fun screenDevice(dx: Double, dy: Double, dz: Double, e: Entity, d: Double): PointF? {
            if (-dz < 0.05 * sqrt(dx * dx + dy * dy + dz * dz)) { edges += EdgeItem(e, d, dx < 0); return null }
            val x = (w / 2.0 + f * dx / -dz).toFloat(); val y = (h / 2.0 - f * dy / -dz).toFloat()
            if (x < -30 || x > w + 30) { edges += EdgeItem(e, d, x < 0); return null }
            return PointF(x, y)
        }
        fun screenWorld(east: Double, north: Double, up: Double, e: Entity, d: Double): PointF? {
            val r = rot ?: return null
            return screenDevice(r[0] * east + r[3] * north + r[6] * up, r[1] * east + r[4] * north + r[7] * up, r[2] * east + r[5] * north + r[8] * up, e, d)
        }
        fun findBox(pt: PointF?, c: String, dist: Double?, gate: Float, unique: Boolean): PersonTrack? {
            var l = tracks.values.filter { it.id !in claimed && it.cls == c && it.hits >= 2 }
            if (pt != null) l = l.filter { abs(it.rect.centerX() - pt.x) < gate + it.rect.width() / 2 }
            if (dist != null) l = l.filter { it.depth <= 0 || abs(it.depth - dist) < max(2.5, 0.6 * dist) }
            if (l.isEmpty()) return null
            if (l.size == 1) return l[0]
            if (unique || pt == null) return null
            val s = l.sortedBy { abs(it.rect.centerX() - pt.x) }
            return if (abs(s[0].rect.centerX() - pt.x) * 2 < abs(s[1].rect.centerX() - pt.x)) s[0] else null
        }

        /** 框的距離是否與量到的距離吻合（手機高度差約 0.6 m；藍牙距離誤差大另外放寬） */
        fun rangeOK(t: PersonTrack, r: Double, precise: Boolean): Boolean {
            if (t.depth <= 0) return !precise
            val horiz = if (r > 0.65) sqrt(r * r - 0.36) else r
            val tol = 0.8 + 0.35 * r + (if (precise) 0.0 else 0.6 + 0.4 * r)
            return abs(t.depth - horiz) < tol || abs(t.depth - r) < tol
        }
        /** v1.5.5 近距推定：寧可不貼，也不能貼錯人。
         *  畫面中距離吻合的同類框只有一個，而且附近其他黃金瞳用戶都能確定「不是這個框」才貼 */
        fun nearGuess(e: Entity, d: Double, c: String, precise: Boolean): PersonTrack? {
            if (d >= 8) return null
            var box: PersonTrack? = null
            nearBind[e.id]?.let { b -> if (now - b.second < 2000) tracks[b.first]?.let { t0 -> if (t0.id !in claimed && t0.cls == c && rangeOK(t0, d, precise)) box = t0 } }
            if (box == null) {
                val l = tracks.values.filter { it.id !in claimed && it.cls == c && it.hits >= 2 && rangeOK(it, d, precise) }
                if (l.size != 1) return null
                box = l[0]
            }
            val bx = box ?: return null
            for (o in entities) {
                if (o.ref == e.ref || !o.movable) continue
                if (out.any { it.entity.ref == o.ref && it.method.verified }) continue
                val pr = uwb[o.ref]?.takeIf { now - it.t < 3000 }?.distance ?: sonar[o.ref]?.takeIf { now - it.second < 4000 }?.first
                if (pr != null) {
                    if (pr < 0.8) continue                         // 對方手機就在我身上
                    if (!rangeOK(bx, pr, true)) continue           // 距離證明對方不是這個框
                    return null                                    // 對方也可能是這個框 → 分不出來
                }
                val ob = o.bleEid?.let { ble[it] }?.dist
                val og = myLoc?.let { Geo.distance(it.latitude, it.longitude, o.lat, o.lon) }
                if (ob != null || (og ?: 999.0) < 25) {
                    if (precise && ob != null && !rangeOK(bx, ob, false)) continue
                    return null
                }
            }
            return bx
        }

        val ordered = entities.sortedWith(compareByDescending<Entity> { e -> uwb[e.ref]?.let { r -> now - r.t < 1500 } ?: false }.thenByDescending { e -> gaitBind[e.ref] != null })
        for (e in ordered) {
            val (lat, lon) = if (e.movable) smoothed(e) else e.lat to e.lon
            val gd = myLoc?.let { Geo.distance(it.latitude, it.longitude, lat, lon) } ?: 999.0
            val c = cls(e)
            // ① ② UWB
            val r = uwb[e.ref]
            val rd = r?.distance
            if (r != null && now - r.t < 1500 && rd != null) {
                val az = r.azimuth
                if (az != null) {
                    val a = Math.toRadians(if (flipAz) -az else az); val b = Math.toRadians(r.elevation ?: 0.0)
                    val p = screenDevice(sin(a) * cos(b) * rd, sin(b) * rd + 0.35, -cos(a) * cos(b) * rd, e, rd) ?: continue
                    val t = findBox(p, c, rd, 60f, false)
                    if (t != null) { claimed += t.id; put(e, head(t), rd, PlaceMethod.UWB) } else put(e, p, rd, PlaceMethod.UWB)
                    continue
                }
                val t = findBox(null, c, rd, 0f, true)
                if (t != null) { claimed += t.id; put(e, head(t), rd, PlaceMethod.UWB_VISION); continue }
                near += NearItem(e, rd, "UWB"); continue
            }
            // ③ GE-Sonar 聲波距離：畫面中距離吻合的「唯一」人／車框（黏著已確認的框）
            val sr = sonar[e.ref]
            if (sr != null && now - sr.second < 4000) {
                val rd = sr.first
                val sb = sonarBind[e.ref]
                val s0 = if (sb != null && now - sb.second < 2500) tracks[sb.first] else null
                val s1 = if (s0 != null && s0.id !in claimed && (s0.depth <= 0 || abs(s0.depth - rd) < max(1.2, 0.5 * rd))) s0 else null
                // 距離吻合的唯一框，且附近其他用戶都可排除（v1.5.5：不再「畫面只有一人就貼上」）
                val tt = s1 ?: nearGuess(e, rd, c, true)
                if (tt != null) { claimed += tt.id; sonarBind[e.ref] = tt.id to now; put(e, head(tt), rd, PlaceMethod.SONAR); continue }
                near += NearItem(e, rd, "聲波 ${"%.1f".format(rd)}m 定位中"); continue
            }
            // ④ 步態比對（對方正在走路）
            val tid = gaitBind[e.ref]
            val tr = tid?.let { tracks[it] }
            if (tr != null && tr.id !in claimed) {
                claimed += tr.id
                put(e, head(tr), if (tr.depth > 0) tr.depth else gd, PlaceMethod.GAIT); continue
            }
            val b1 = e.bleEid?.let { ble[it] }
            if (e.movable && b1 != null) {
                val tg = nearGuess(e, b1.dist, c, false)
                if (tg != null) { claimed += tg.id; nearBind[e.id] = tg.id to now; put(e, head(tg), if (tg.depth > 0) tg.depth else b1.dist, PlaceMethod.SINGLE); continue }
            }
            val sigma = max(5.0, hypot((myLoc?.accuracy ?: 20f).toDouble(), e.acc))
            if (e.kind == "building" && gd < e.raw.optInt("radius_m", 40) + 20) { near += NearItem(e, gd, "你在建築內"); continue }
            if (e.kind == "merchant" && gd < max(8.0, 0.6 * sigma)) { near += NearItem(e, gd, "就在這裡"); continue }
            val loc = myLoc ?: continue
            val br = Math.toRadians(Geo.bearing(loc.latitude, loc.longitude, lat, lon))
            val dd = min(gd, 80.0)
            val hgt = (when { e.kind == "merchant" -> 2.5; e.kind == "building" -> 8.0; e.movable -> 0.3; else -> 0.8 }) * dd / max(gd, 1.0)
            // v1.5：藍牙偵測得到（一定就在附近，室內 GPS 可能偏差上百公尺）或 GPS 方向誤差 > 20° → 不用 GPS 顯示
            val coneDeg = Math.toDegrees(atan2(sigma, max(gd, 1.0)))
            if (e.movable && (b1 != null || gd < 15 || coneDeg > 20)) { near += NearItem(e, b1?.dist ?: gd, if (b1 != null) "藍牙（方向未知）" else "GPS 誤差大"); continue }
            val estD = gd
            val tooClose = false
            val gp = screenWorld(sin(br) * dd, cos(br) * dd, hgt, e, gd) ?: continue
            // ⑤ 影像鎖定（GPS 誤差錐 ≤ 20° 內的唯一人／車框）
            if (e.movable) {
                val cone = coneDeg + 3
                val gate = (f * tan(Math.toRadians(cone))).toFloat()
                var t: PersonTrack? = null
                val lb = lockBind[e.id]
                if (lb != null && now - lb.second < 3000) {
                    val t0 = tracks[lb.first]
                    if (t0 != null && t0.id !in claimed && abs(t0.rect.centerX() - gp.x) < gate * 1.5f + t0.rect.width() / 2) t = t0
                }
                val tv = t ?: findBox(gp, c, estD, gate, true)
                if (tv != null) { claimed += tv.id; lockBind[e.id] = tv.id to now; put(e, head(tv), if (tv.depth > 0) tv.depth else estD, PlaceMethod.VISION); continue }
                if (coneDeg > 10 || tooClose) { near += NearItem(e, estD, "GPS 誤差大"); continue }
            }
            put(e, gp, gd, PlaceMethod.GPS)
        }
        return Triple(out, near, edges)
    }
}
