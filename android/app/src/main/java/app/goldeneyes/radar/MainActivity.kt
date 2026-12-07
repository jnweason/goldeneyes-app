// 黃金瞳 Android：AR 雷達主畫面
package app.goldeneyes.radar

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.widget.*
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.*
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors
import kotlin.math.roundToInt

object AppState {
    var ble: BleSvc? = null
    var myEid = 0
    /** 目前未讀訊息數（-1＝尚未取得） */
    @Volatile var unread = -1
    /** 目前待確認的好友申請數（-1＝尚未取得） */
    @Volatile var friendReq = -1
    /** App 畫面（雷達或面板）是否在前景 */
    var fg = false
    private var uiCount = 0
    /** 雷達或面板畫面出現：停止背景服務 */
    fun uiStart(c: android.content.Context) { uiCount++; if (uiCount == 1) { fg = true; BgService.stop(c) } }
    /** 所有畫面都離開（回桌面、關螢幕、切到其他 App）：依設定交給背景服務，或停止麥克風與藍牙 */
    fun uiStop(c: android.content.Context) {
        uiCount = maxOf(0, uiCount - 1)
        if (uiCount > 0) return
        fg = false
        if (Config.bgAllowed && Config.token != null) { ble?.stopScan(); BgService.start(c) }
        else { if (!Config.sosActive) ble?.stop(); SonarEngine.get(c).stop() }
    }
    var entities: List<Entity> = emptyList()
    var lastSync = JSONObject()
}

class MainActivity : AppCompatActivity() {
    private val dp by lazy { resources.displayMetrics.density }
    private lateinit var root: FrameLayout
    private lateinit var preview: PreviewView
    private lateinit var overlay: BubbleOverlay
    private lateinit var statusLbl: TextView
    private lateinit var noticeLbl: TextView
    private lateinit var visBtn: Button
    private lateinit var nearTitle: TextView
    private lateinit var nearScroll: HorizontalScrollView
    private lateinit var nearBar: LinearLayout
    private lateinit var edgeLeft: LinearLayout
    private lateinit var edgeRight: LinearLayout
    private lateinit var sosBtn: SosHoldButton
    private var serverVersion = ""
    private var fastSync = false
    private val push by lazy { PushClient(lifecycleScope) }
    // GE-Sonar 聲波測距
    private val sonarEng by lazy { SonarEngine.get(this) }
    private val sonarLink by lazy { SonarLink(sonarEng) }
    private val sonarRanges = HashMap<Int, Pair<Double, Long>>()
    private val noSonarUntil = HashMap<Int, Long>()
    private val sonarNext = HashMap<Int, Long>()
    private var sonarIdleSince = 0L
    private val sonarFails = HashMap<Int, Int>()
    private var lastSonarTry = 0L
    private var lastMoveSent = 0L
    private var lastMoveSpeed = -1.0
    /** 附近用戶回報的狀態（版本、麥克風、附近互動、是否在雷達畫面） */
    private val peerCap = HashMap<Int, Pair<String, Long>>()
    private val myCap: String get() = "v${Config.VERSION},m${if (sonarEng.running) 1 else 0},u2,f${if (started) 1 else 0}"
    private var syncAgain = false

    private lateinit var location: LocationSvc
    private lateinit var orient: OrientationSvc
    private lateinit var motion: MotionSvc
    private lateinit var ble: BleSvc
    private lateinit var uwb: UwbSvc
    private var detector: PersonDetector? = null
    private val fusion = FusionEngine()
    private val analysisExec = Executors.newSingleThreadExecutor()

    private var loops: Job? = null
    private var syncing = false
    private var syncError: String? = null
    private var visible = true
    private var myId = 0
    private var started = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Config.init(this)
        location = LocationSvc(this); orient = OrientationSvc(this); motion = MotionSvc(this)
        ble = AppState.ble ?: BleSvc(applicationContext).also { AppState.ble = it }
        uwb = UwbSvc(this, lifecycleScope)
        buildUi()
        Perf.start()
        // 預熱網頁引擎（第一次建立 WebView 約需 0.3–0.5 秒，先在背景做掉，開面板時就不必等）
        root.post { try { android.webkit.WebView(applicationContext).destroy() } catch (_: Throwable) {} }
    }

    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); setIntent(intent) }
    /** 點通知進來：打開指定面板（訊息／好友） */
    private fun openFromNotification() {
        val p = intent?.getStringExtra("open_panel") ?: return
        intent?.removeExtra("open_panel")
        root.postDelayed({ openPanel(p) }, 300)
    }
    override fun onResume() {
        super.onResume()
        openFromNotification()
        if (Config.token == null) { stopAll(); startActivity(Intent(this, WebPanelActivity::class.java).putExtra("panel", "auth")); return }
        val need = requiredPerms().filter { ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED }
        if (need.isNotEmpty() && !asked) { asked = true; requestPermissions(need.toTypedArray(), 7); return }
        startAll()
    }
    private var asked = false
    override fun onRequestPermissionsResult(code: Int, perms: Array<out String>, res: IntArray) {
        super.onRequestPermissionsResult(code, perms, res)
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED)
            toast("需要定位權限才能顯示附近的人、車與店家")
        startAll()
    }
    override fun onPause() { super.onPause(); stopAll() }
    override fun onStart() { super.onStart(); AppState.uiStart(this) }
    override fun onStop() { super.onStop(); AppState.uiStop(this) }

    private fun requiredPerms(): List<String> {
        val l = mutableListOf(Manifest.permission.CAMERA, Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
        if (Build.VERSION.SDK_INT >= 31) l += listOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT)
        if (Build.VERSION.SDK_INT >= 31 && packageManager.hasSystemFeature("android.hardware.uwb")) l += "android.permission.UWB_RANGING"
        if (Build.VERSION.SDK_INT >= 33) l += Manifest.permission.POST_NOTIFICATIONS
        l += Manifest.permission.RECORD_AUDIO          // 聲波測距
        return l
    }
    private fun has(p: String) = ContextCompat.checkSelfPermission(this, p) == PackageManager.PERMISSION_GRANTED

    private fun startAll() {
        if (started) return
        started = true
        sonarLink.send = { to, data -> push.relay(to, data) }
        sonarLink.onRange = { peer, d -> sonarFails[peer] = 0; sonarRanges[peer] = d to System.currentTimeMillis() }
        sonarLink.onFail = { peer ->
            val n = (sonarFails[peer] ?: 0) + 1; sonarFails[peer] = n
            sonarNext[peer] = System.currentTimeMillis() + 1000
            if (n >= 4) { noSonarUntil[peer] = System.currentTimeMillis() + 30_000; sonarFails[peer] = 0 }
        }
        push.onRelay = { from, data -> sonarLink.handle(from, data) }
        push.onMove = { from, _, cap -> if (cap != null) peerCap[from] = cap to System.currentTimeMillis() }
        push.onRelayFail = { to -> noSonarUntil[to] = System.currentTimeMillis() + 20_000 }
        if (has(Manifest.permission.ACCESS_FINE_LOCATION) || has(Manifest.permission.ACCESS_COARSE_LOCATION)) location.start()
        orient.start(); motion.start()
        if (Build.VERSION.SDK_INT < 31 || has(Manifest.permission.BLUETOOTH_SCAN)) ble.start()
        if (has(Manifest.permission.CAMERA)) startCamera()
        loops = lifecycleScope.launch {
            launch { while (isActive) { tick(); delay(33) } }
            // 即時推播連線中：有人移動時立刻同步，定時同步放慢為 3 秒（備援）；沒有推播：附近有人每 1 秒，否則 2 秒
            // v1.5.7 省電：有即時推播、附近沒人且自己靜止 → 每 8 秒同步（有人靠近時推播會立即喚醒）
            launch { while (isActive) { doSync(); delay(if (push.connected) (if (!fastSync && motion.walkSpeed < 0.1) 8000 else 3000) else if (fastSync) 1000 else 2000) } }
            launch { while (isActive) { delay(1000); evaluateGait() } }
            launch { while (isActive) { sonarStep(); delay(150) } }
            launch { loadMe(); while (isActive) { refreshEid(); delay(240_000) } }
        }
        if (Config.sosActive) SosService.start(this)
        push.onPoke = { if (syncing) syncAgain = true else lifecycleScope.launch { doSync() } }
        push.start()
    }
    private fun stopAll() {
        if (!started) return
        started = false
        // 開面板時只停相機與運算（介面更順）；藍牙信標與麥克風保留，回到桌面時由 AppState.uiStop 決定是否交給背景服務
        loops?.cancel(); push.stop(); location.stop(); orient.stop(); motion.stop(); uwb.stopAll()
        try { ProcessCameraProvider.getInstance(this).get().unbindAll() } catch (_: Exception) {}
    }

    private fun startCamera() {
        val f = ProcessCameraProvider.getInstance(this)
        f.addListener({
            val p = f.get()
            val pv = Preview.Builder().build().also { it.setSurfaceProvider(preview.surfaceProvider) }
            if (detector == null) detector = PersonDetector(this).also { d -> d.rotProvider = { orient.rot } }
            val det = detector!!
            @Suppress("DEPRECATION")
            val an = ImageAnalysis.Builder().setTargetResolution(android.util.Size(360, 480))   // 模型只需 320 px，較小影像省電
                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_RGBA_8888).build()
            an.setAnalyzer(analysisExec) { det.process(it) }
            try { p.unbindAll(); p.bindToLifecycle(this, CameraSelector.DEFAULT_BACK_CAMERA, pv, an) } catch (e: Exception) { toast("相機無法啟動：${e.message}") }
        }, ContextCompat.getMainExecutor(this))
    }

    // ───────── 同步 ─────────
    private suspend fun loadMe() {
        try { val d = Api.call("me") as? JSONObject; myId = d?.optJSONObject("user")?.optInt("id") ?: d?.optInt("id") ?: 0; uwb.myId = myId } catch (e: ApiException) { if (e.unauthorized) logout() } catch (_: Exception) {}
    }
    private suspend fun refreshEid() {
        try {
            val d = Api.call("code_mine") as? JSONObject ?: return
            AppState.myEid = d.optLong("code").toInt()
            ble.setEid(AppState.myEid, Config.sosActive)
        } catch (_: Exception) {}
    }
    private suspend fun doSync() {
        val loc = location.location ?: return
        if (syncing || Config.token == null) return
        syncing = true
        try {
            val b = JSONObject().put("lat", loc.latitude).put("lon", loc.longitude).put("acc", loc.accuracy.roundToInt())
                .put("speed", if (loc.hasSpeed()) loc.speed.toDouble() else 0.0).put("platform", "android").put("uwb", if (uwb.supported) 1 else 0)
            orient.heading?.let { b.put("heading", it.roundToInt()) }
            if (loc.hasAltitude()) { b.put("alt", loc.altitude); if (Build.VERSION.SDK_INT >= 26 && loc.hasVerticalAccuracy()) b.put("alt_acc", loc.verticalAccuracyMeters.toDouble()) }
            if (AppState.myEid != 0) b.put("ble_eid", AppState.myEid)
            motion.encoded?.let { b.put("motion", it); b.put("motion_t", (motion.lastT + fusion.serverOffsetMs).toLong()) }
            val sent = System.currentTimeMillis().toDouble()
            val d = Api.call("sync", b) as? JSONObject ?: JSONObject()
            val now = System.currentTimeMillis().toDouble()
            if (d.has("server_ms")) fusion.serverOffsetMs = d.getDouble("server_ms") - (sent + now) / 2
            AppState.lastSync = d
            AppState.entities = (d.optJSONArray("entities") ?: JSONArray()).objects().mapNotNull { Entity.parse(it) }
            visible = d.optInt("visible", 0) == 1
            (d.optJSONArray("uwb_inbox") ?: JSONArray()).objects().forEach { uwb.receive(it.optInt("from"), it.optString("kind"), it.optString("payload")) }
            serverVersion = d.optString("version", serverVersion)
            PanelBundle.update(this@MainActivity, serverVersion)
            fastSync = AppState.entities.any { e -> e.movable && (Geo.distance(loc.latitude, loc.longitude, e.lat, e.lon) < 100 || (e.bleEid?.let { ble.sightings.containsKey(it) } ?: false)) }
            // v1.5.7 省電：60 m 內（或藍牙偵測到）有使用手機的黃金瞳用戶才開麥克風聲波；沒人 30 秒後關閉；附近沒人時藍牙改省電掃描
            val needSonar = AppState.entities.any { e -> e.movable && (e.platform == "ios" || e.platform == "android") &&
                ((e.bleEid?.let { ble.sightings.containsKey(it) } ?: false) || Geo.distance(loc.latitude, loc.longitude, e.lat, e.lon) < 60) }
            val nowMs = System.currentTimeMillis()
            if (needSonar) { sonarIdleSince = 0L; if (!sonarEng.running && has(Manifest.permission.RECORD_AUDIO)) sonarEng.start() }
            else { if (sonarIdleSince == 0L) sonarIdleSince = nowMs; if (sonarEng.running && nowMs - sonarIdleSince > 30_000) sonarEng.stop() }
            ble.setFast(fastSync || needSonar)
            val seen = AppState.entities.filter { e -> e.bleEid?.let { ble.sightings.containsKey(it) } ?: false }.map { it.ref }.toSet()
            uwb.maintain(AppState.entities, seen) { Geo.distance(loc.latitude, loc.longitude, it.lat, it.lon) }
            syncError = null
            updateNotice(d); updateVisButton()
            setUnread(d.optInt("unread") + d.optInt("pending"))
            // v1.5.11 好友申請：數量增加 → 手機預設提示聲／震動＋畫面提示
            val fr = d.optInt("friend_req")
            if (AppState.friendReq >= 0 && fr > AppState.friendReq) { MsgAlert.play(this@MainActivity); toast("👋 收到新的好友申請（共 $fr 個待確認）") }
            AppState.friendReq = fr
        } catch (e: ApiException) { if (e.unauthorized) logout() else syncError = e.message }
        catch (e: Exception) { syncError = "網路連線失敗" }
        finally {
            syncing = false
            if (syncAgain) { syncAgain = false; lifecycleScope.launch { doSync() } }
        }
    }
    private fun evaluateGait() {
        ble.prune()
        val ents = AppState.entities; val bl = HashMap(ble.sightings); val uw = HashMap(uwb.readings); val loc = location.location
        detector?.let { d -> perceptExec.execute { fusion.evaluate(ents, d, bl, uw, loc) } }
    }
    // v1.5.4 感知執行緒：人物追蹤預測、身分比對、標籤位置在背景算；主執行緒只負責畫
    private val perceptExec = Executors.newSingleThreadExecutor()
    @Volatile private var perceptBusy = false
    private val mainH = android.os.Handler(android.os.Looper.getMainLooper())

    // ───────── 每幀 ─────────
    private fun tick() {
        val w = overlay.width; val h = overlay.height
        if (w == 0) return
        // 上一幀還沒算完：略過這幀（絕不讓主執行緒等）
        if (perceptBusy) { Perf.count("感知略過"); return }
        val det = detector
        det?.viewW = w; det?.viewH = h; det?.ensureFocal()
        val f = det?.fView?.takeIf { it > 0 } ?: (w / 2.0 / Math.tan(Math.toRadians(32.5)))
        powerTune(det)
        // 人、車、裝置、求救一律即時顯示；店家與大樓由「顯示附近」控制
        val shown = if (Config.showNearby) AppState.entities else AppState.entities.filter { it.kind != "merchant" && it.kind != "building" }
        val rot = orient.rot?.clone(); val uw = HashMap(uwb.readings); val bl = HashMap(ble.sightings); val loc = location.location
        val flip = Config.flipAzimuth; val sr = HashMap(sonarRanges); val boxes = Config.showBoxes
        perceptBusy = true
        perceptExec.execute {
            val t0 = System.nanoTime()
            det?.predict(rot)          // 每幀依手機朝向與目標速度更新框：標籤即時跟隨
            val tracks = det?.tracks ?: emptyMap()
            val res = fusion.place(shown, w, h, f, rot, tracks, uw, bl, loc, flip, sr)
            val bx = if (boxes) tracks.values.map { RectF(it.rect) to it.cls } else emptyList()
            Perf.time("感知運算", (System.nanoTime() - t0) / 1e6)
            mainH.post {
                perceptBusy = false
                if (!started) return@post
                val t1 = System.nanoTime(); Perf.section = "畫面更新（標籤）"
                render(res, bx, det)
                Perf.section = "閒置"; Perf.time("畫面更新", (System.nanoTime() - t1) / 1e6)
            }
        }
    }
    private fun render(res: Triple<List<Placement>, List<NearItem>, List<EdgeItem>>, bx: List<Pair<RectF, String>>, det: PersonDetector?) {
        val (places, near, edges) = res
        overlay.debug = Config.showBoxes
        overlay.update(places, bx)
        renderNear(if (Config.showNearby) near else near.filter { it.entity.kind == "sos" })
        renderEdges(if (Config.showNearby) edges else edges.filter { it.entity.kind == "sos" })
        val st = ArrayList<String>()
        val l = location.location
        st += if (l != null) "GPS ±${l.accuracy.roundToInt()}m" else "等待 GPS…"
        st += if (uwb.supported) "UWB ${uwb.activeCount}" else "無 UWB"
        st += "藍牙 ${ble.sightings.size}"
        if (sonarEng.running) st += "聲波 ${sonarLink.ok}"
        val nowMs = System.currentTimeMillis()
        sonarRanges.entries.firstOrNull { nowMs - it.value.second < 4000 && fusion.lastMethod[AppState.entities.firstOrNull { e -> e.ref == it.key }?.id ?: ""] != PlaceMethod.SONAR.label }?.let { en ->
            AppState.entities.firstOrNull { it.ref == en.key }?.let { e -> st += "${e.name} ${"%.1f".format(en.value.first)}m（把鏡頭對準對方）" }
        }
        st += "人 ${det?.lastPersons ?: 0} · 車 ${det?.lastVehicles ?: 0}"
        det?.error?.let { st += it }
        if (thermal >= 2) st += "🌡降溫模式"
        uwb.lastError?.let { st += it }
        NetStats.median?.let { st += "伺服器 ${it.roundToInt()} ms" + (NetStats.srvAvg?.let { s -> "（主機 ${s.roundToInt()} ms）" } ?: "") }
        if (push.connected) st += "⚡即時"
        if (!Config.showNearby) st += "附近清單已隱藏"
        syncError?.let { st += "同步失敗：$it" }
        val s = st.joinToString(" · ")
        if (statusLbl.text != s) statusLbl.text = s
        val err = syncError != null
        if (err != lastErrBg) { lastErrBg = err; statusLbl.background = round(if (err) Color.argb(220, 229, 57, 53) else Color.argb(140, 0, 0, 0), 10f) }
    }
    private var lastErrBg: Boolean? = null
    private var msgDot: View? = null
    private var msgBadge: TextView? = null
    private var msgCount = -1          // -1：還不知道（第一次同步不響鈴）
    /** 更新【訊息】未讀提示（綠點閃爍＋紅底則數） */
    private fun setUnread(n: Int) {
        val prev = AppState.unread
        if (prev >= 0 && n > prev) MsgAlert.play(this)      // 背景服務已提示過的不重複響
        AppState.unread = n
        if (n == 0) MsgAlert.clear(this)
        if (n == msgCount) return
        msgCount = n
        val dot = msgDot ?: return; val bd = msgBadge ?: return
        dot.animate().cancel(); dot.clearAnimation()
        if (n <= 0) { dot.visibility = View.INVISIBLE; bd.visibility = View.INVISIBLE; return }
        bd.text = if (n > 99) "99+" else n.toString(); bd.visibility = View.VISIBLE; dot.visibility = View.VISIBLE
        dot.startAnimation(android.view.animation.AlphaAnimation(1f, 0.15f).apply { duration = 600; repeatMode = android.view.animation.Animation.REVERSE; repeatCount = android.view.animation.Animation.INFINITE })
    }

    private fun sonarDesc(e: Entity): String {
        val now = System.currentTimeMillis()
        var son = sonarRanges[e.ref]?.let { if (now - it.second < 6000) "聲波 ${"%.2f".format(it.first)}m" else null }
            ?: sonarLink.lastFail[e.ref]?.let { "聲波失敗：$it" } ?: "聲波：未量測"
        val c = peerCap[e.ref]
        son += if (c != null && now - c.second < 12_000) {
            val kv = c.first.split(",").filter { it.length > 1 }.associate { it.substring(0, 1) to it.substring(1) }
            val parts = mutableListOf("App ${kv["v"] ?: "?"}")
            parts += if (kv["m"] == "1") "麥克風 ✓" else "⚠︎ 麥克風未啟動（請對方允許麥克風）"
            parts += if (kv["f"] == "1") "雷達畫面開啟中" else "⚠︎ 雷達畫面未開啟（在其他頁面或背景）"
            " · 對方狀態：" + parts.joinToString(" · ")
        } else " · 對方狀態：未回報（對方需 1.5.2 版以上，且 App 開在雷達畫面）"
        return son
    }

    // ───────── 聲波測距排程 ─────────
    private fun sonarStep() {
        val now = System.currentTimeMillis()
        val sp = motion.walkSpeed
        if (push.connected && now - lastMoveSent > (if (kotlin.math.abs(sp - lastMoveSpeed) > 0.3) 500 else 3000)) { push.sendMove(sp, myCap); lastMoveSent = now; lastMoveSpeed = sp }
        if (!sonarEng.running || !push.connected || sonarLink.busy || now - lastSonarTry < 250) return
        val loc = location.location
        val cand = AppState.entities.filter { e ->
            e.movable && (e.platform == "ios" || e.platform == "android") && (noSonarUntil[e.ref] ?: 0) < now &&
                ((e.bleEid?.let { ble.sightings.containsKey(it) } ?: false) || (loc?.let { Geo.distance(it.latitude, it.longitude, e.lat, e.lon) < 60 } ?: false)) &&
                !(uwb.readings[e.ref]?.let { now - it.t < 1500 && it.azimuth != null } ?: false) &&
                (sonarNext[e.ref] ?: 0L) < now
        }.minByOrNull { sonarRanges[it.ref]?.second ?: 0L } ?: return
        lastSonarTry = now
        // 已對應到畫面人物者每 1 秒、其他每 0.3 秒（避免聲波運算佔滿 CPU）
        sonarNext[cand.ref] = now + (if (fusion.lastMethod[cand.id] == PlaceMethod.SONAR.label) 1000 else 300)
        sonarLink.range(cand.ref)
    }

    // ───────── 省電與降溫 ─────────
    private var lastTune = 0L
    private var lastRot: FloatArray? = null
    private val thermal: Int get() = if (Build.VERSION.SDK_INT >= 29) (getSystemService(POWER_SERVICE) as android.os.PowerManager).currentThermalStatus else 0
    private fun powerTune(det: PersonDetector?) {
        val now = System.currentTimeMillis()
        if (det == null || now - lastTune < 500) return
        lastTune = now
        val r = orient.rot
        var camMoving = false
        val p = lastRot
        if (r != null && p != null) { var dsum = 0f; for (i in 0 until 9) dsum += kotlin.math.abs(r[i] - p[i]); camMoving = dsum > 0.12f }
        lastRot = r?.copyOf()
        val loc = location.location
        val nearest = AppState.entities.filter { it.movable }.minOfOrNull { e ->
            uwb.readings[e.ref]?.distance ?: e.bleEid?.let { ble.sightings[it]?.dist } ?: loc?.let { Geo.distance(it.latitude, it.longitude, e.lat, e.lon) } ?: 999.0
        } ?: 9999.0
        // v1.5.7 省電：100 m 內沒有黃金瞳用戶 → 每 1.5 秒偵測一次；有人移動或手機在動 → 10 次/秒；都靜止 → 4 次/秒
        var iv = if (nearest > 100 && !Config.showBoxes) 1500L else if (det.anyMoving || camMoving) 100L else 250L
        val th = thermal
        if (th >= 3) iv *= 5 else if (th >= 2) iv = (iv * 5) / 2
        det.intervalMs = iv
    }

    private var nearKey = ""
    private fun renderNear(list: List<NearItem>) {
        val key = list.joinToString(",") { "${it.entity.id}:${(it.distance / 2).toInt()}:${it.source}" }
        if (key == nearKey) return; nearKey = key
        nearBar.removeAllViews()
        nearScroll.visibility = if (list.isEmpty()) View.GONE else View.VISIBLE
        nearTitle.visibility = nearScroll.visibility
        for (n in list) {
            val b = TextView(this)
            b.text = "${n.entity.name.take(10)}  " + if (n.entity.kind == "building") n.source else "約 ${maxOf(1, n.distance.roundToInt())}m · ${n.source}"
            b.setTextColor(Color.rgb(25, 25, 25)); b.textSize = 14f; b.setTypeface(null, Typeface.BOLD)
            b.setPadding((14 * dp).toInt(), (8 * dp).toInt(), (14 * dp).toInt(), (8 * dp).toInt())
            b.background = GradientDrawable().apply { setColor(Color.WHITE); cornerRadius = 20 * dp; setStroke((2 * dp).toInt(), BubbleOverlay.dotColor(n.entity)) }
            b.setOnClickListener { openEntity(n.entity) }
            nearBar.addView(b, LinearLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT).apply { marginEnd = (8 * dp).toInt() })
        }
    }
    private var edgeKey = ""
    private fun renderEdges(list: List<EdgeItem>) {
        val key = list.joinToString("") { "${it.entity.id}${it.left}${(it.distance / 5).toInt()}" }
        if (key == edgeKey) return; edgeKey = key
        edgeLeft.removeAllViews(); edgeRight.removeAllViews()
        for (e in list.sortedBy { it.distance }.take(8)) {
            val t = TextView(this); t.textSize = 12f; t.setTextColor(Color.WHITE)
            t.text = if (e.left) "‹ ${e.entity.name.take(8)} ${e.distance.toInt()}m" else "${e.entity.name.take(8)} ${e.distance.toInt()}m ›"
            t.setPadding((8 * dp).toInt(), (4 * dp).toInt(), (8 * dp).toInt(), (4 * dp).toInt())
            t.background = GradientDrawable().apply { setColor(Color.argb(165, 0, 0, 0)); cornerRadius = 12 * dp; setStroke((1.5f * dp).toInt(), BubbleOverlay.color(e.entity.kind)) }
            t.setOnClickListener { openEntity(e.entity) }
            (if (e.left) edgeLeft else edgeRight).addView(t, LinearLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT).apply { bottomMargin = (6 * dp).toInt() })
        }
    }
    private fun updateNotice(d: JSONObject) {
        var t = ""
        if (d.optInt("visible", 0) == 0) t = "你目前是隱身狀態：別人看不到你，你也看不到附近的人與車。點左上「雷達」開啟。"
        else if (d.has("zone") && !d.isNull("zone")) t = "你在屏蔽區「${d.optString("zone")}」內：位置不會公開，也不會被記錄。"
        if (d.optBoolean("drive_lock")) t = "車速超過 15 km/h：互動已鎖定。"
        noticeLbl.text = t; noticeLbl.visibility = if (t.isEmpty()) View.GONE else View.VISIBLE
    }
    private fun updateVisButton() {
        visBtn.text = if (visible) "● 雷達 開" else "○ 隱身中"
        visBtn.background = round(if (visible) Color.rgb(201, 151, 28) else Color.argb(200, 60, 60, 60), 20f)
    }
    private fun toggleVisible() {
        lifecycleScope.launch {
            try {
                val d = Api.call("update_profile", JSONObject().put("is_visible", if (visible) 0 else 1)) as? JSONObject
                visible = d?.optInt("is_visible", 0) == 1
                updateVisButton(); toast(if (visible) "已公開：附近開啟雷達的人可以看到你" else "已隱身：位置已從伺服器移除")
                doSync()
            } catch (e: Exception) { toast(e.message ?: "失敗") }
        }
    }

    // ───────── 面板 ─────────
    private fun openEntity(e: Entity) = when (e.kind) {
        "building" -> openPanel("building", JSONObject().put("id", e.ref))
        "sos" -> openPanel("sosd", JSONObject().put("id", e.ref))
        else -> openPanel("entity", JSONObject().put("entity", e.raw))
    }
    fun openPanel(p: String, data: JSONObject = JSONObject()) {
        if (android.os.SystemClock.elapsedRealtime() - Perf.tapT > 1000) Perf.tap()
        data.put("entities", JSONArray(AppState.entities.map { it.raw }))
        if (p == "diag") data.put("native", nativeDiag())
        AppState.lastSync.optJSONObject("me")?.let { data.put("me", it) }
        data.put("show_nearby", Config.showNearby)
        val s = AppState.lastSync
        if (s.length() > 0) data.put("sync", JSONObject().put("place", s.opt("place") ?: JSONObject.NULL).put("drive_lock", s.optBoolean("drive_lock")))
        val l = location.location
        val i = Intent(this, WebPanelActivity::class.java).putExtra("panel", p).putExtra("data", data.toString())
        if (l != null) i.putExtra("pos", "${l.latitude},${l.longitude},${l.accuracy.roundToInt()},${l.altitude},${if (Build.VERSION.SDK_INT >= 26 && l.hasVerticalAccuracy()) l.verticalAccuracyMeters.roundToInt() else 0}")
        startActivity(i)
    }
    private fun logout() { Config.token = null; stopAll(); startActivity(Intent(this, WebPanelActivity::class.java).putExtra("panel", "auth")) }
    private fun askServer() {
        val et = EditText(this); et.setText(Config.server)
        AlertDialog.Builder(this).setTitle("伺服器網址").setMessage("黃金瞳網站的網址（結尾為 /goldeneyes/）").setView(et)
            .setNegativeButton("取消", null).setPositiveButton("儲存") { _, _ -> val t = et.text.toString().trim(); if (t.startsWith("https://")) Config.server = t }.show()
    }
    private fun showMenu(anchor: View) {
        val m = PopupMenu(this, anchor)
        val items = listOf(
            "信標模式（顯示定位碼）" to { openPanel("beacon") },
            "建築、樓層與定位碼" to { openPanel("codes") },
            "屏蔽區" to { openPanel("zones") },
            "連線診斷" to { openPanel("diag") },
            "偵錯：顯示人車偵測框與定位方式" to { Config.showBoxes = !Config.showBoxes },
            "UWB 方向左右反轉（校正用）" to { Config.flipAzimuth = !Config.flipAzimuth; toast(if (Config.flipAzimuth) "已反轉 UWB 左右方向" else "已恢復 UWB 預設方向") },
            "伺服器設定" to { askServer() },
        )
        items.forEachIndexed { i, it -> m.menu.add(0, i, i, it.first) }
        m.setOnMenuItemClickListener { items[it.itemId].second(); true }
        m.show()
    }

    // ───────── 畫面 ─────────
    private fun round(c: Int, r: Float) = GradientDrawable().apply { setColor(c); cornerRadius = r * dp }
    private fun toast(t: String) = Toast.makeText(this, t, Toast.LENGTH_SHORT).show()

    private fun buildUi() {
        root = FrameLayout(this); root.setBackgroundColor(Color.BLACK)
        preview = PreviewView(this).apply { scaleType = PreviewView.ScaleType.FILL_CENTER }
        root.addView(preview, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        overlay = BubbleOverlay(this).apply { onTap = { openEntity(it) }; topLimit = 110 * dp }
        root.addView(overlay, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))

        val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding((12 * dp).toInt(), (36 * dp).toInt(), (12 * dp).toInt(), 0) }
        val top = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        visBtn = Button(this).apply { setTextColor(Color.WHITE); textSize = 14f; isAllCaps = false; setOnClickListener { toggleVisible() } }
        top.addView(visBtn, LinearLayout.LayoutParams(WRAP_CONTENT, (40 * dp).toInt()))
        top.addView(View(this), LinearLayout.LayoutParams(0, 1, 1f))
        val menu = Button(this).apply { text = "⋯"; textSize = 22f; setTextColor(Color.WHITE); background = round(Color.argb(140, 0, 0, 0), 20f) }
        menu.setOnClickListener { showMenu(it) }
        top.addView(menu, LinearLayout.LayoutParams((44 * dp).toInt(), (44 * dp).toInt()))
        col.addView(top)
        statusLbl = TextView(this).apply { setTextColor(Color.WHITE); textSize = 12f; setPadding((10 * dp).toInt(), (5 * dp).toInt(), (10 * dp).toInt(), (5 * dp).toInt()); maxLines = 2 }
        col.addView(statusLbl, LinearLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT).apply { topMargin = (8 * dp).toInt() })
        noticeLbl = TextView(this).apply { setTextColor(Color.WHITE); textSize = 13f; visibility = View.GONE; background = round(Color.argb(210, 120, 60, 0), 10f); setPadding((10 * dp).toInt(), (6 * dp).toInt(), (10 * dp).toInt(), (6 * dp).toInt()) }
        col.addView(noticeLbl, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT).apply { topMargin = (6 * dp).toInt() })
        root.addView(col, FrameLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT, Gravity.TOP))

        edgeLeft = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        edgeRight = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; gravity = Gravity.END }
        root.addView(edgeLeft, FrameLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT, Gravity.START or Gravity.CENTER_VERTICAL).apply { marginStart = (6 * dp).toInt() })
        root.addView(edgeRight, FrameLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT, Gravity.END or Gravity.CENTER_VERTICAL).apply { marginEnd = (6 * dp).toInt() })

        val bottom = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        nearTitle = TextView(this).apply { text = "附近（距離太近，GPS 無法判斷方向）"; setTextColor(Color.WHITE); textSize = 12f; visibility = View.GONE; setShadowLayer(4f, 0f, 1f, Color.BLACK); setPadding((12 * dp).toInt(), 0, 0, (4 * dp).toInt()) }
        bottom.addView(nearTitle)
        nearScroll = HorizontalScrollView(this).apply { visibility = View.GONE; isHorizontalScrollBarEnabled = false }
        nearBar = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; setPadding((12 * dp).toInt(), 0, (12 * dp).toInt(), (8 * dp).toInt()) }
        nearScroll.addView(nearBar)
        bottom.addView(nearScroll)
        val navRow = FrameLayout(this)
        val nav = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; setBackgroundColor(Color.argb(235, 13, 13, 13)) }
        listOf("訊息" to "chats", "店家" to "shops", "SPACER" to "", "救援" to "rescue", "我的" to "me").forEach { (t, p) ->
            if (t == "SPACER") { nav.addView(View(this), LinearLayout.LayoutParams(0, (60 * dp).toInt(), 1f)); return@forEach }
            val b = TextView(this).apply {
                text = t; gravity = Gravity.CENTER; textSize = 15f; setTypeface(null, Typeface.BOLD)
                setTextColor(if (p == "rescue") Color.rgb(255, 138, 128) else Color.WHITE)
                setOnClickListener { openPanel(p) }
                // 手指一碰就有回饋（震動＋記錄時間）
                setOnTouchListener { v, ev -> if (ev.action == MotionEvent.ACTION_DOWN) { Perf.tap(); v.performHapticFeedback(android.view.HapticFeedbackConstants.VIRTUAL_KEY) }; false }
            }
            if (p == "chats") {
                // 新訊息提示：文字左上方綠色閃爍小點、右下方紅底白字則數
                val cell = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER; setOnClickListener { openPanel(p) }
                    setOnTouchListener { v, ev -> if (ev.action == MotionEvent.ACTION_DOWN) { Perf.tap(); v.performHapticFeedback(android.view.HapticFeedbackConstants.VIRTUAL_KEY) }; false } }
                msgDot = View(this).apply { background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(Color.rgb(34, 217, 102)) }; visibility = View.INVISIBLE }
                cell.addView(msgDot, LinearLayout.LayoutParams((9 * dp).toInt(), (9 * dp).toInt()).apply { gravity = Gravity.TOP; topMargin = (18 * dp).toInt(); rightMargin = (2 * dp).toInt() })
                b.setOnClickListener(null); b.setOnTouchListener(null); b.isClickable = false
                cell.addView(b, LinearLayout.LayoutParams(WRAP_CONTENT, MATCH_PARENT))
                msgBadge = TextView(this).apply {
                    textSize = 11f; setTypeface(null, Typeface.BOLD); setTextColor(Color.WHITE); gravity = Gravity.CENTER
                    minWidth = (18 * dp).toInt(); setPadding((5 * dp).toInt(), 0, (5 * dp).toInt(), 0)
                    background = GradientDrawable().apply { cornerRadius = 9 * dp; setColor(Color.rgb(229, 41, 41)) }; visibility = View.INVISIBLE
                }
                cell.addView(msgBadge, LinearLayout.LayoutParams(WRAP_CONTENT, (18 * dp).toInt()).apply { gravity = Gravity.BOTTOM; bottomMargin = (14 * dp).toInt(); leftMargin = (1 * dp).toInt() })
                nav.addView(cell, LinearLayout.LayoutParams(0, (60 * dp).toInt(), 1f))
                return@forEach
            }
            nav.addView(b, LinearLayout.LayoutParams(0, (60 * dp).toInt(), 1f))
        }
        navRow.addView(nav, FrameLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT, Gravity.BOTTOM))
        sosBtn = SosHoldButton(this).apply {
            onFire = { openPanel("sos", JSONObject().put("start", true)) }
            onTap = { if (Config.sosActive) openPanel("sos") else toast("緊急求救：請按住 SOS 連續 3 秒") }
        }
        navRow.addView(sosBtn, FrameLayout.LayoutParams((134 * dp).toInt(), (134 * dp).toInt(), Gravity.CENTER_HORIZONTAL or Gravity.BOTTOM).apply { bottomMargin = (-26 * dp).toInt() })
        bottom.addView(navRow)
        root.addView(bottom, FrameLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT, Gravity.BOTTOM))
        setContentView(root)
        updateVisButton()
    }

    /** 連線診斷（顯示在網頁面板） */
    private fun nativeDiag(): JSONObject {
        fun row(ok: Boolean?, t: String, sub: String = "") = JSONObject().put("ok", ok ?: JSONObject.NULL).put("t", t).put("s", sub)
        val rows = JSONArray()
        val l = location.location
        rows.put(row(l != null, if (l != null) "GPS 已定位（±${l.accuracy.roundToInt()}m）" else "尚未取得 GPS", if ((l?.accuracy ?: 99f) > 20) "室內 GPS 誤差大，10 m 內改用 UWB／藍牙／影像判斷" else ""))
        rows.put(row(orient.heading != null, if (orient.heading != null) "方向感測正常" else "沒有方向資料"))
        val det = detector
        rows.put(row(if (det?.error == null) true else false, "人車偵測：" + (det?.engine ?: "未啟動"), "每秒 ${"%.0f".format(det?.fps ?: 0.0)} 次（依情況自動調整）· 每次 ${(det?.latencyMs ?: 0.0).roundToInt()} ms · 目前畫面 ${det?.lastPersons ?: 0} 人、${det?.lastVehicles ?: 0} 車 · 追蹤中 ${det?.tracks?.size ?: 0} 個" + (det?.error?.let { " · $it" } ?: "")))
        rows.put(row(if (thermal < 2) true else null, "手機溫度：" + listOf("正常", "微溫", "偏熱（已降低偵測頻率）", "過熱（已大幅降低偵測頻率）", "過熱", "過熱", "過熱")[thermal.coerceIn(0, 6)]))
        rows.put(row(if (uwb.supported) true else null, if (uwb.supported) "UWB：支援（可與其他 UWB Android 精準測距測向）" else "UWB：此機型沒有", uwb.lastError ?: ""))
        rows.put(row(true, "藍牙信標：偵測到 ${ble.sightings.size} 支黃金瞳裝置", if (AppState.myEid != 0) "我的臨時 ID ${AppState.myEid}" else "尚未取得臨時 ID"))
        rows.put(row(syncError == null, if (syncError == null) "伺服器同步正常（後台版本 ${serverVersion.ifEmpty { "未知" }}）" else "同步失敗：$syncError", if (serverVersion.startsWith("1.0")) "後台仍是舊版，請執行一鍵部署更新網站" else ""))
        val peers = JSONArray()
        for (e in AppState.entities) {
            if (!e.movable) continue
            val gd = l?.let { Geo.distance(it.latitude, it.longitude, e.lat, e.lon).roundToInt().toString() } ?: "?"
            val b = e.bleEid?.let { ble.sightings[it] }
            val r = uwb.readings[e.ref]
            val u = when {
                r != null && System.currentTimeMillis() - r.t < 2000 -> "測距中 ${"%.2f".format(r.distance ?: -1.0)}m" + (if (r.azimuth != null) " · 有方向" else "")
                e.platform == "android" && e.uwb && uwb.supported -> "建立中（雙方都需開著雷達畫面）"
                e.platform == "ios" -> "對方是 iPhone（Android↔iPhone 無 UWB 互通）"
                else -> "不支援"
            }
            peers.put(row(if (r != null) true else if (b != null) null else false, "${e.name}：目前以「${fusion.lastMethod[e.id] ?: "附近列"}」顯示",
                "平台 ${e.platform} · GPS 距離 ${gd}m · 藍牙 ${b?.let { "%.1fm".format(it.dist) } ?: "未偵測"} · UWB $u · " + sonarDesc(e)))
        }
        rows.put(row(sonarEng.running, if (sonarEng.running) "聲波測距：運作中" else "聲波測距：未啟動", sonarEng.error ?: "成功 ${sonarLink.ok} 次 · 失敗 ${sonarLink.fail} 次 · 替別人回應 ${sonarLink.served} 次 · 背景執行 ${if (Config.bgAllowed) "允許" else "不允許"}"))
        rows.put(row(if (push.connected) true else if (push.unavailable) null else false, if (push.connected) "即時推播：已連線（有人移動會立即更新）" else if (push.unavailable) "即時推播：這台伺服器不支援（共享主機），改用每 1–2 秒同步" else "即時推播：連線中…"))
        return JSONObject().put("rows", rows).put("peers", peers).put("net", NetStats.json()).put("app_ver", Config.VERSION).put("perf", Perf.rows())
    }
}
