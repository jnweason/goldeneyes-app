// 黃金瞳 Android：SOS 前景服務——螢幕關閉、App 在背景也持續回報位置、電量，並以藍牙高功率廣播求救信標
package app.goldeneyes.radar

import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.BatteryManager
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import kotlinx.coroutines.*
import org.json.JSONObject
import kotlin.math.roundToInt

class SosService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var loc: LocationSvc? = null

    companion object {
        fun start(c: Context) {
            Config.init(c); Config.sosActive = true
            val i = Intent(c, SosService::class.java)
            try { if (Build.VERSION.SDK_INT >= 26) c.startForegroundService(i) else c.startService(i) } catch (_: Exception) {}
        }
        fun stop(c: Context) {
            Config.init(c); Config.sosActive = false
            AppState.ble?.setEid(AppState.myEid, false)
            c.stopService(Intent(c, SosService::class.java))
        }
    }

    override fun onBind(i: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Config.init(this)
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) nm.createNotificationChannel(NotificationChannel("sos", "緊急求救", NotificationManager.IMPORTANCE_HIGH))
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val n = NotificationCompat.Builder(this, "sos").setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle("黃金瞳 SOS 求救中").setContentText("持續回報你的位置與藍牙求救信標，點此開啟")
            .setOngoing(true).setContentIntent(open).build()
        try {
            if (Build.VERSION.SDK_INT >= 29) startForeground(77, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION or ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            else startForeground(77, n)
        } catch (e: Exception) {
            try { if (Build.VERSION.SDK_INT >= 29) startForeground(77, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION) else startForeground(77, n) } catch (_: Exception) { stopSelf(); return START_NOT_STICKY }
        }
        if (loc == null) {
            loc = LocationSvc(this).also { it.start() }
            val ble = AppState.ble ?: BleSvc(applicationContext).also { AppState.ble = it }
            scope.launch {
                if (AppState.myEid == 0) try { AppState.myEid = ((Api.call("code_mine") as? JSONObject)?.optLong("code") ?: 0L).toInt() } catch (_: Exception) {}
                if (AppState.myEid != 0) ble.setEid(AppState.myEid, true)
                while (isActive && Config.sosActive) { beat(); delay(20_000) }
                stopSelf()
            }
        }
        return START_STICKY
    }

    private suspend fun beat() {
        val l = loc?.location ?: return
        val b = JSONObject().put("lat", l.latitude).put("lon", l.longitude).put("acc", l.accuracy.roundToInt())
        if (l.hasAltitude()) { b.put("alt", l.altitude); if (Build.VERSION.SDK_INT >= 26 && l.hasVerticalAccuracy()) b.put("alt_acc", l.verticalAccuracyMeters.toDouble()) }
        val bat = (getSystemService(Context.BATTERY_SERVICE) as BatteryManager).getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        if (bat in 0..100) b.put("battery", bat)
        try { val d = JSONObject(Config.sosDetails); d.keys().forEach { k -> b.put(k, d.get(k)) } } catch (_: Exception) {}
        try { Api.call("sos_start", b) } catch (_: Exception) {}
    }

    override fun onDestroy() { scope.cancel(); loc?.stop(); super.onDestroy() }
}
