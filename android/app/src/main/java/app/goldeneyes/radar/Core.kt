// 黃金瞳 Android：設定、API、資料模型、幾何與步態比對（與 iOS、Python 模擬同一套演算法）
package app.goldeneyes.radar

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import kotlin.math.*

object Config {
    const val DEFAULT_SERVER = "https://103-17-9-230.sslip.io/goldeneyes/"
    const val VERSION = "1.5.11"
    private lateinit var ctx: Context
    fun init(c: Context) { ctx = c.applicationContext }
    private val sp get() = ctx.getSharedPreferences("ge", Context.MODE_PRIVATE)
    var server: String
        get() = sp.getString("server", DEFAULT_SERVER) ?: DEFAULT_SERVER
        set(v) { sp.edit().putString("server", if (v.endsWith("/")) v else "$v/").apply() }
    var token: String?
        get() = sp.getString("token", null)
        set(v) { sp.edit().putString("token", v).apply() }
    var flipAzimuth: Boolean
        get() = sp.getBoolean("flipAz", false)
        set(v) { sp.edit().putBoolean("flipAz", v).apply() }
    var showBoxes: Boolean
        get() = sp.getBoolean("boxes", false)
        set(v) { sp.edit().putBoolean("boxes", v).apply() }
    /** 背景執行：螢幕關閉、使用其他 App 時仍讓附近的人辨識你（預設允許） */
    var bgAllowed: Boolean
        get() = sp.getBoolean("bg", true)
        set(v) { sp.edit().putBoolean("bg", v).apply() }
    var showNearby: Boolean
        get() = sp.getBoolean("showNearby", false)
        set(v) { sp.edit().putBoolean("showNearby", v).apply() }
    var sosActive: Boolean
        get() = sp.getBoolean("sos", false)
        set(v) { sp.edit().putBoolean("sos", v).apply() }
    var sosDetails: String
        get() = sp.getString("sosDetails", "{}") ?: "{}"
        set(v) { sp.edit().putString("sosDetails", v).apply() }
}

/** 伺服器回應時間統計（最近 20 次同步） */
object NetStats {
    private val total = ArrayDeque<Double>(); private val srv = ArrayDeque<Double>()
    private var n = 0
    @Synchronized fun add(ms: Double, s: Double?) {
        n++; if (n == 1) return          // 第一次含 TLS 握手，不列入
        total.addLast(ms); if (total.size > 20) total.removeFirst()
        if (s != null) { srv.addLast(s); if (srv.size > 20) srv.removeFirst() }
    }
    val avg: Double? @Synchronized get() = if (total.isEmpty()) null else total.average()
    val median: Double? @Synchronized get() = if (total.isEmpty()) null else total.sorted()[total.size / 2]
    val srvAvg: Double? @Synchronized get() = if (srv.isEmpty()) null else srv.average()
    @Synchronized fun json(): JSONObject {
        val o = JSONObject(); if (total.isEmpty()) return o
        o.put("avg", total.average()).put("median", total.sorted()[total.size / 2]).put("min", total.min()).put("max", total.max()).put("count", total.size)
        if (srv.isNotEmpty()) o.put("srv", srv.average())
        return o
    }
}

class ApiException(msg: String, val unauthorized: Boolean = false) : Exception(msg)

object Api {
    suspend fun call(action: String, body: JSONObject = JSONObject()): Any? = withContext(Dispatchers.IO) {
        val conn = URL(Config.server + "api/?a=" + action).openConnection() as HttpURLConnection
        try {
            conn.requestMethod = "POST"; conn.connectTimeout = 10000; conn.readTimeout = 12000; conn.doOutput = true
            conn.setRequestProperty("Content-Type", "application/json")
            Config.token?.let { conn.setRequestProperty("X-Token", it) }
            val t0 = System.nanoTime()
            conn.outputStream.use { it.write(body.toString().toByteArray()) }
            val code = conn.responseCode
            val text = (if (code in 200..299) conn.inputStream else conn.errorStream)?.bufferedReader()?.use { it.readText() } ?: ""
            val obj = try { JSONObject(text) } catch (e: Exception) { throw ApiException("伺服器回應異常（$code）") }
            if (action == "sync") NetStats.add((System.nanoTime() - t0) / 1e6, if (obj.has("srv_ms")) obj.optDouble("srv_ms") else null)
            if (obj.optBoolean("ok")) return@withContext obj.opt("data")
            throw ApiException(obj.optString("error", "發生錯誤"), code == 401)
        } finally { conn.disconnect() }
    }
}

data class Entity(
    val id: String, val kind: String, val ref: Int, val name: String, val text: String,
    val lat: Double, val lon: Double, val acc: Double, val uwb: Boolean, val platform: String,
    val bleEid: Int?, val motion: DoubleArray?, val motionT: Double?, val floorLabel: String?, val raw: JSONObject,
) {
    val recvAt = System.currentTimeMillis()
    val speed get() = raw.optDouble("speed", 0.0)
    val heading: Double? get() = if (raw.has("heading") && !raw.isNull("heading")) raw.optDouble("heading") else null
    val age get() = raw.optDouble("age", 0.0)
    val movable get() = kind == "person" || kind == "vehicle" || kind == "device"
    val isFriend get() = raw.optInt("friend", 0) == 1
    /** 標籤第二行的訊息 */
    val bubbleMessage: String get() = when (kind) {
        "merchant" -> text.ifEmpty { if (raw.has("rating") && !raw.isNull("rating")) "★${raw.optDouble("rating")}（${raw.optInt("reviews")}）" else "店家" }
        "building" -> "${raw.optInt("people")} 人在內" + (if (raw.optInt("sos") > 0) " · ⚠ 求救" else "")
        "sos" -> text.ifEmpty { "求救中" }
        else -> (floorLabel?.let { "$it · " } ?: "") + text
    }
    companion object {
        fun parse(o: JSONObject): Entity? {
            if (!o.has("id") || !o.has("lat")) return null
            val m = o.optString("motion", "")
            return Entity(
                o.getString("id"), o.optString("kind"), o.optInt("ref"), o.optString("name", "?"), o.optString("text", ""),
                o.getDouble("lat"), o.getDouble("lon"), o.optDouble("acc", 20.0), o.optInt("uwb", 0) == 1, o.optString("platform", "web"),
                if (o.isNull("ble_eid") || !o.has("ble_eid")) null else o.optLong("ble_eid").toInt(),
                if (m.isNotEmpty() && m != "null") m.split(",").mapNotNull { it.toDoubleOrNull()?.div(10.0) }.toDoubleArray() else null,
                if (o.isNull("motion_t") || !o.has("motion_t")) null else o.getDouble("motion_t"),
                o.optString("floor_label", "").ifEmpty { null }, o,
            )
        }
    }
}

object Geo {
    fun distance(a1: Double, o1: Double, a2: Double, o2: Double): Double {
        val p1 = Math.toRadians(a1); val p2 = Math.toRadians(a2); val dp = p2 - p1; val dl = Math.toRadians(o2 - o1)
        val h = sin(dp / 2).pow(2) + cos(p1) * cos(p2) * sin(dl / 2).pow(2)
        return 2 * 6371008.8 * asin(min(1.0, sqrt(h)))
    }
    fun bearing(a1: Double, o1: Double, a2: Double, o2: Double): Double {
        val p1 = Math.toRadians(a1); val p2 = Math.toRadians(a2); val dl = Math.toRadians(o2 - o1)
        val y = sin(dl) * cos(p2); val x = cos(p1) * sin(p2) - sin(p1) * cos(p2) * cos(dl)
        return (Math.toDegrees(atan2(y, x)) + 360) % 360
    }
    fun angDiff(a: Double, b: Double): Double { var d = (a - b) % 360; if (d > 180) d -= 360; if (d < -180) d += 360; return d }
}

object BubbleMath {
    fun effD(d: Double) = max(d, 0.5)
    fun scale(de: Double) = max(0.52, min(1.45, (10 / de).pow(0.62)))
    fun opacity(de: Double) = max(0.72, min(1.0, 1 - (de - 5) * 0.008))
    fun nextLod(d: Double, p: Int?): Int {
        val h = 0.12
        return when (p) {
            null -> if (d < 8) 1 else if (d <= 25) 2 else 3
            1 -> if (d < 8 * (1 + h)) 1 else if (d <= 25 * (1 + h)) 2 else 3
            2 -> if (d < 8 * (1 - h)) 1 else if (d > 25 * (1 + h)) 3 else 2
            else -> if (d < 8 * (1 - h)) 1 else if (d < 25 * (1 - h)) 2 else 3
        }
    }
}

/** 步態比對：與 fusion/gait_sim.py 驗證版一致 */
object Gait {
    private const val FS = 10.0
    const val N = 40
    fun bandpass(x: DoubleArray): DoubleArray {
        val n = x.size; val mean = x.average(); val v = DoubleArray(n) { x[it] - mean }
        val half = n / 2; val re = DoubleArray(half + 1); val im = DoubleArray(half + 1)
        for (k in 0..half) {
            val f = k * FS / n; if (f < 1.0 || f > 3.2) continue
            var r = 0.0; var i = 0.0
            for (t in 0 until n) { val a = -2 * PI * k * t / n; r += v[t] * cos(a); i += v[t] * sin(a) }
            re[k] = r; im[k] = i
        }
        return DoubleArray(n) { t ->
            var s = 0.0
            for (k in 0..half) {
                if (re[k] == 0.0 && im[k] == 0.0) continue
                val w = if (k == 0 || (n % 2 == 0 && k == half)) 1.0 else 2.0
                val a = 2 * PI * k * t / n
                s += w * (re[k] * cos(a) - im[k] * sin(a))
            }
            s / n
        }
    }
    private fun rms(x: DoubleArray) = sqrt(x.sumOf { it * it } / max(1, x.size))
    private fun domFreq(x: DoubleArray): Double {
        val m = 256; var best = 0.0; var bf = 0.0
        for (k in 1 until m / 2) {
            val f = k * FS / m; if (f < 0.8 || f > 3.5) continue
            var r = 0.0; var i = 0.0
            for (t in x.indices) { val a = -2 * PI * k * t / m; r += x[t] * cos(a); i += x[t] * sin(a) }
            val p = r * r + i * i; if (p > best) { best = p; bf = f }
        }
        return bf
    }
    private fun corr(a: DoubleArray, b: DoubleArray): Double {
        if (a.size < 6) return -1.0
        val ma = a.average(); val mb = b.average(); var sab = 0.0; var saa = 0.0; var sbb = 0.0
        for (i in a.indices) { val x = a[i] - ma; val y = b[i] - mb; sab += x * y; saa += x * x; sbb += y * y }
        return if (saa < 1e-12 || sbb < 1e-12) -1.0 else sab / sqrt(saa * sbb)
    }
    /** acc：對方手機垂直加速度（向上為正）；boxY：人物框中心 y ÷ 框高（向下為正）。null = 沒在走路 */
    fun score(acc: DoubleArray, boxY: DoubleArray): Double? {
        if (acc.size != N || boxY.size != N) return null
        val a = bandpass(acc); val y = bandpass(boxY)
        if (rms(a) < 0.5 || rms(y) < 0.012) return null
        if (abs(domFreq(a) - domFreq(y)) > 0.35) return -0.5
        var best = -1.0
        for (lag in -4..4) {
            val c = if (lag >= 0) corr(a.copyOfRange(lag, N), y.copyOfRange(0, N - lag)) else corr(a.copyOfRange(0, N + lag), y.copyOfRange(-lag, N))
            best = max(best, c)
        }
        return best
    }
}

fun JSONArray.objects(): List<JSONObject> = (0 until length()).mapNotNull { optJSONObject(it) }

/** v1.5.8 收到新訊息：使用手機預設的通知提示聲與震動（跟隨手機的響鈴／震動／靜音模式） */
object MsgAlert {
    private var lastT = 0L
    fun play(c: android.content.Context) {
        val now = System.currentTimeMillis()
        if (now - lastT < 1500) return            // 連續多則只響一次
        lastT = now
        val am = c.getSystemService(android.content.Context.AUDIO_SERVICE) as android.media.AudioManager
        val mode = am.ringerMode
        if (mode == android.media.AudioManager.RINGER_MODE_NORMAL) {
            try {
                val uri = android.media.RingtoneManager.getDefaultUri(android.media.RingtoneManager.TYPE_NOTIFICATION)
                android.media.RingtoneManager.getRingtone(c.applicationContext, uri)?.apply {
                    audioAttributes = android.media.AudioAttributes.Builder().setUsage(android.media.AudioAttributes.USAGE_NOTIFICATION_COMMUNICATION_INSTANT)
                        .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
                    play()
                }
            } catch (_: Throwable) {}
        }
        if (mode != android.media.AudioManager.RINGER_MODE_SILENT) {
            try {
                val v = if (android.os.Build.VERSION.SDK_INT >= 31) (c.getSystemService(android.os.VibratorManager::class.java)).defaultVibrator
                        else @Suppress("DEPRECATION") (c.getSystemService(android.content.Context.VIBRATOR_SERVICE) as android.os.Vibrator)
                v.vibrate(android.os.VibrationEffect.createWaveform(longArrayOf(0, 180, 120, 180), -1))
            } catch (_: Throwable) {}
        }
    }
    /** App 在背景：發出系統通知（手機預設通知聲／震動） */
    fun notify(c: android.content.Context, n: Int) = notifyText(c, "你有新訊息（共 $n 則未讀）", "chats", 79, n)
    /** 通用：發出系統通知，點通知回到 App 並打開指定面板（chats＝訊息、friends＝好友） */
    fun notifyText(c: android.content.Context, text: String, panel: String, id: Int, n: Int) {
        val nm = c.getSystemService(android.app.NotificationManager::class.java)
        if (android.os.Build.VERSION.SDK_INT >= 26) nm.createNotificationChannel(android.app.NotificationChannel("msg", "新訊息與好友申請", android.app.NotificationManager.IMPORTANCE_HIGH))
        val it = android.content.Intent(c, MainActivity::class.java).putExtra("open_panel", panel).addFlags(android.content.Intent.FLAG_ACTIVITY_SINGLE_TOP or android.content.Intent.FLAG_ACTIVITY_CLEAR_TOP)
        val open = android.app.PendingIntent.getActivity(c, id, it, android.app.PendingIntent.FLAG_IMMUTABLE or android.app.PendingIntent.FLAG_UPDATE_CURRENT)
        val nt = androidx.core.app.NotificationCompat.Builder(c, "msg").setSmallIcon(android.R.drawable.sym_action_chat)
            .setContentTitle("黃金瞳").setContentText(text).setNumber(n)
            .setPriority(androidx.core.app.NotificationCompat.PRIORITY_HIGH).setDefaults(androidx.core.app.NotificationCompat.DEFAULT_ALL)
            .setAutoCancel(true).setContentIntent(open).build()
        try { nm.notify(id, nt) } catch (_: Throwable) {}
    }
    fun clear(c: android.content.Context) { try { c.getSystemService(android.app.NotificationManager::class.java).cancel(79) } catch (_: Throwable) {} }
}
