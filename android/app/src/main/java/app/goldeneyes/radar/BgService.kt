// 黃金瞳 Android：背景執行服務（v1.5）
// 使用者允許「背景執行」時，App 離開畫面（螢幕關閉、放口袋、使用其他 App）仍持續：
//   定位與同步、即時推播、藍牙身分信標、回應別人的聲波測距、回報步行狀態
// 讓附近開著黃金瞳的人，仍能準確辨識「這個人／這台車是你」。通知列會常駐提示，可隨時在「我的 → 背景執行」關閉。
package app.goldeneyes.radar

import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import kotlinx.coroutines.*
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.roundToInt

class BgService : Service() {
    companion object {
        @Volatile var running = false; private set
        fun start(c: Context) {
            try { val i = Intent(c, BgService::class.java); if (Build.VERSION.SDK_INT >= 26) c.startForegroundService(i) else c.startService(i) } catch (_: Throwable) {}
        }
        fun stop(c: Context) { try { c.stopService(Intent(c, BgService::class.java)) } catch (_: Throwable) {} }
    }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var loc: LocationSvc? = null
    private var motion: MotionSvc? = null
    private var push: PushClient? = null
    private var link: SonarLink? = null
    private var syncing = false
    private var again = false

    override fun onBind(i: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Config.init(this)
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) nm.createNotificationChannel(NotificationChannel("bg", "背景執行", NotificationManager.IMPORTANCE_LOW))
        val open = PendingIntent.getActivity(this, 1, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val n = NotificationCompat.Builder(this, "bg").setSmallIcon(android.R.drawable.ic_menu_mylocation)
            .setContentTitle("黃金瞳背景執行中").setContentText("附近的黃金瞳用戶可以準確辨識你（可在「我的」關閉）")
            .setOngoing(true).setContentIntent(open).build()
        val types = listOf(
            if (Build.VERSION.SDK_INT >= 30) ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE else 0,
            if (Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION or ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE else 0,
            if (Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION else 0,
        )
        var ok = false
        for (t in types) {
            try { if (Build.VERSION.SDK_INT >= 29 && t != 0) startForeground(78, n, t) else startForeground(78, n); ok = true; break } catch (_: Throwable) {}
        }
        if (!ok || !Config.bgAllowed || Config.token == null || AppState.fg) {
            if (ok) try { stopForeground(STOP_FOREGROUND_REMOVE) } catch (_: Throwable) {}
            stopSelf(); return START_NOT_STICKY
        }
        if (!running) begin()
        return START_STICKY
    }

    private fun begin() {
        running = true
        loc = LocationSvc(this).also { it.start() }
        motion = MotionSvc(this).also { it.start() }
        val eng = SonarEngine.get(this)
        eng.start()
        val l = SonarLink(eng); link = l
        val p = PushClient(scope); push = p
        l.send = { to, data -> p.relay(to, data) }
        p.onRelay = { from, data -> l.handle(from, data) }
        p.onPoke = { if (syncing) again = true else scope.launch { sync() } }
        p.start()
        val ble = AppState.ble ?: BleSvc(applicationContext).also { AppState.ble = it }
        scope.launch {
            if (AppState.myEid == 0) try { AppState.myEid = ((Api.call("code_mine") as? JSONObject)?.optLong("code") ?: 0L).toInt() } catch (_: Exception) {}
            if (AppState.myEid != 0) ble.setEid(AppState.myEid, Config.sosActive)
            var lastMv = 0L; var lastSp = -1.0
            var tick = 0
            while (isActive) {
                if (tick % 3 == 0) sync()
                val sp = motion?.walkSpeed ?: 0.0
                val now = System.currentTimeMillis()
                if (p.connected && now - lastMv > (if (kotlin.math.abs(sp - lastSp) > 0.3) 500 else 3000)) { p.sendMove(sp, "v${Config.VERSION},m${if (eng.running) 1 else 0},u2,f0"); lastMv = now; lastSp = sp }
                tick++; delay(1000)
            }
        }
    }

    private suspend fun sync() {
        val l = loc?.location ?: return
        if (syncing || Config.token == null) return
        syncing = true
        try {
            val b = JSONObject().put("lat", l.latitude).put("lon", l.longitude).put("acc", l.accuracy.roundToInt())
                .put("speed", if (l.hasSpeed()) l.speed.toDouble() else 0.0).put("platform", "android").put("uwb", 0)
            if (AppState.myEid != 0) b.put("ble_eid", AppState.myEid)
            val d = Api.call("sync", b) as? JSONObject
            if (d != null) {
                AppState.entities = (d.optJSONArray("entities") ?: JSONArray()).objects().mapNotNull { Entity.parse(it) }
                // 背景收到新訊息：系統通知（手機預設通知聲／震動）
                val n = d.optInt("unread") + d.optInt("pending")
                if (AppState.unread >= 0 && n > AppState.unread) MsgAlert.notify(this, n)
                if (n == 0) MsgAlert.clear(this)
                AppState.unread = n
                val fr = d.optInt("friend_req")
                if (AppState.friendReq >= 0 && fr > AppState.friendReq) MsgAlert.notifyText(this, "收到新的好友申請（共 $fr 個待確認）", "friends", 80, fr)
                AppState.friendReq = fr
            }
        } catch (_: Exception) {} finally {
            syncing = false
            if (again) { again = false; scope.launch { sync() } }
        }
    }

    override fun onDestroy() {
        running = false
        scope.cancel(); push?.stop(); loc?.stop(); motion?.stop()
        // 使用者在面板中關閉背景執行（主畫面不在前景）→ 一併停止麥克風與藍牙廣播
        if (!AppState.fg) { SonarEngine.get(this).stop(); if (!Config.sosActive) AppState.ble?.stop() }
        super.onDestroy()
    }
}
