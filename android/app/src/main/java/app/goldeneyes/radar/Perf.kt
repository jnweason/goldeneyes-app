// 黃金瞳 Android：效能監測與面板套件（v1.5.4）
package app.goldeneyes.radar

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL

/** 主執行緒監測、各段耗時、面板反應時間（顯示在「連線診斷 → 效能」） */
object Perf {
    @Volatile var section = "閒置"
    private val lock = Any()
    private var stalls = 0
    private var maxStall = 0.0
    private var maxSec = ""
    private val recent = ArrayDeque<Pair<Double, String>>()
    private val ema = HashMap<String, Double>()
    private val peak = HashMap<String, Double>()
    private val counters = HashMap<String, Int>()
    private val rate = HashMap<String, Double>()
    private var lastRate = SystemClock.elapsedRealtime()
    @Volatile var tapT = 0L
    @Volatile var panelOpenMs = -1.0
    @Volatile var panelContentMs = -1.0
    @Volatile var panelSource = "尚未載入"
    private var started = false

    fun start() {
        if (started) return
        started = true
        val main = Handler(Looper.getMainLooper())
        Thread({
            var sentAt = 0L; var reported = false; var sec = ""
            val answered = java.util.concurrent.atomic.AtomicBoolean(true)
            while (true) {
                try { Thread.sleep(50) } catch (_: InterruptedException) { return@Thread }
                val now = SystemClock.elapsedRealtime()
                if (answered.get()) {
                    if (reported) record((now - sentAt).toDouble(), sec)
                    reported = false; sentAt = now; answered.set(false)
                    main.post { answered.set(true) }
                } else if (!reported && now - sentAt > 100) { reported = true; sec = section }
                if (now - lastRate >= 1000) synchronized(lock) {
                    for ((k, v) in counters) rate[k] = v * 1000.0 / (now - lastRate)
                    counters.clear(); lastRate = now
                }
            }
        }, "ge-watchdog").apply { isDaemon = true; priority = Thread.MIN_PRIORITY; start() }
    }
    private fun record(ms: Double, sec: String) {
        if (ms > 4000) return              // App 在背景被暫停後恢復，不算卡頓
        synchronized(lock) {
            stalls++
            if (ms > maxStall) { maxStall = ms; maxSec = sec }
            recent.addLast(ms to sec); if (recent.size > 8) recent.removeFirst()
        }
    }
    fun time(key: String, ms: Double) = synchronized(lock) {
        ema[key] = (ema[key] ?: ms) * 0.9 + ms * 0.1
        peak[key] = maxOf((peak[key] ?: 0.0) * 0.995, ms)
    }
    fun count(key: String, n: Int = 1) = synchronized(lock) { counters[key] = (counters[key] ?: 0) + n }
    fun tap() { tapT = SystemClock.elapsedRealtime() }
    fun panelOpened() { if (tapT > 0) panelOpenMs = (SystemClock.elapsedRealtime() - tapT).toDouble() }
    fun panelContent() { if (tapT > 0) panelContentMs = (SystemClock.elapsedRealtime() - tapT).toDouble() }

    fun rows(): JSONArray = synchronized(lock) {
        fun row(ok: Boolean?, t: String, s: String = "") = JSONObject().put("ok", ok ?: JSONObject.NULL).put("t", t).put("s", s)
        fun f(k: String) = ema[k]?.let { "%.1f ms（最高 %.0f）".format(it, peak[k] ?: it) } ?: "—"
        val a = JSONArray()
        val rs = recent.toList().takeLast(4).joinToString("、") { "%.0f ms（%s）".format(it.first, it.second) }
        a.put(row(if (stalls == 0) true else if (maxStall < 250) null else false,
            if (stalls == 0) "主執行緒：沒有卡頓" else "主執行緒卡頓 $stalls 次，最久 ${maxStall.toInt()} ms",
            if (stalls == 0) "按鈕與畫面操作都即時回應（每 50 ms 檢查一次）" else "最久那次正在：$maxSec。最近：$rs"))
        a.put(row((ema["畫面更新"] ?: 0.0) < 8, "主執行緒每幀：畫面更新 ${f("畫面更新")}", "標籤位置、附近清單、狀態列（目標 8 ms 以下）"))
        a.put(row(null, "背景感知運算：${f("感知運算")}", "人物追蹤、身分比對（在背景執行緒，不影響按鈕）"))
        a.put(row(null, "藍牙事件 ${(rate["藍牙事件"] ?: 0.0).toInt()} 次/秒（每 0.25 秒整批處理）", "掉幀（感知來不及）${(rate["感知略過"] ?: 0.0).toInt()} 次/秒"))
        a.put(row(if (panelOpenMs < 0) null else panelOpenMs < 300,
            if (panelOpenMs < 0) "面板反應：尚未量測" else "面板反應：點按 → 出現 %.0f ms · 內容 %s".format(panelOpenMs, if (panelContentMs < 0) "—" else "%.0f ms".format(panelContentMs)),
            "面板來源：$panelSource"))
        a
    }
}

/** 面板套件：panel.php（網頁＋樣式＋程式合成單一檔案）存在手機，開面板不必等網路下載網頁 */
object PanelBundle {
    @Volatile private var downloading = false
    private fun prefs(c: Context) = c.getSharedPreferences("ge_panel", Context.MODE_PRIVATE)
    private fun file(c: Context) = File(c.filesDir, "panel.html")
    fun version(c: Context): String = prefs(c).getString("ver", "") ?: ""

    /** 手機內的套件（伺服器網址相同才使用） */
    fun html(c: Context): String? {
        val f = file(c)
        if (!f.exists() || prefs(c).getString("srv", "") != Config.server) return null
        return try { f.readText() } catch (_: Exception) { null }
    }
    /** 伺服器版本與手機內套件不同 → 背景下載 */
    fun update(c: Context, serverVersion: String) {
        if (serverVersion.isEmpty() || downloading) return
        val p = prefs(c)
        if (p.getString("ver", "") == serverVersion && p.getString("srv", "") == Config.server) return
        downloading = true
        val app = c.applicationContext; val srv = Config.server
        Thread {
            try {
                val conn = URL(srv + "panel.php?v=" + serverVersion).openConnection() as HttpURLConnection
                conn.connectTimeout = 10000; conn.readTimeout = 15000; conn.useCaches = false
                val ver = conn.getHeaderField("X-GE-Version") ?: ""
                if (conn.responseCode == 200 && ver.isNotEmpty()) {
                    val body = conn.inputStream.bufferedReader().use { it.readText() }
                    if (body.length > 20_000 && body.contains("GE_open")) {
                        val tmp = File(app.filesDir, "panel.tmp"); tmp.writeText(body); tmp.renameTo(file(app))
                        prefs(app).edit().putString("ver", ver).putString("srv", srv).apply()
                    }
                }
                conn.disconnect()
            } catch (_: Exception) {} finally { downloading = false }
        }.start()
    }
}
