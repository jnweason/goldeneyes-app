// 黃金瞳 Android：UWB 超寬頻精準測距測向（Jetpack androidx.core.uwb）
// 配對流程（透過伺服器信箱交換參數，雙方都開著 App 即自動完成）：
//   user id 較小者 = Controller：送 and_ctrl {addr, ch, pre, sid}
//   較大者 = Controlee：收到後回 and_addr {addr}，並開始測距
//   Controller 收到 and_addr 後開始測距
// 註：目前 Android 公開 API 僅支援 Android↔Android（FiRa）。iPhone↔Android 手機之間沒有公開互通方式，會自動改用藍牙＋影像。
package app.goldeneyes.radar

import android.content.Context
import android.content.pm.PackageManager
import android.util.Base64
import androidx.core.uwb.*
import kotlinx.coroutines.*
import org.json.JSONObject
import kotlin.random.Random

data class UwbReading(var distance: Double?, var azimuth: Double?, var elevation: Double?, var t: Long)

class UwbSvc(private val ctx: Context, private val scope: CoroutineScope) {
    val supported: Boolean = ctx.packageManager.hasSystemFeature("android.hardware.uwb")
    private val mgr: UwbManager? = if (supported) try { UwbManager.createInstance(ctx) } catch (e: Throwable) { null } else null
    var myId = 0
    val readings = HashMap<Int, UwbReading>()
    private val sessions = HashMap<Int, Job>()
    private val pendingCtrl = HashMap<Int, UwbControllerSessionScope>()
    private val lastOffer = HashMap<Int, Long>()
    var lastError: String? = null; private set
    val activeCount get() = readings.values.count { System.currentTimeMillis() - it.t < 2000 }

    /** 每次同步後呼叫：對 60 m 內、同樣有 UWB 的 Android 用戶建立連線（最多 6 位） */
    fun maintain(entities: List<Entity>, near: Set<Int>, dist: (Entity) -> Double) {
        if (mgr == null || myId == 0) return
        val now = System.currentTimeMillis()
        val cands = entities.filter { it.kind == "person" || it.kind == "device" || it.kind == "vehicle" }
            .filter { it.uwb && it.platform == "android" && (it.ref in near || dist(it) < 120) }.sortedBy { if (it.ref in near) 0.0 else dist(it) }.take(6)
        val keep = cands.map { it.ref }.toSet()
        for (id in sessions.keys.toList()) if (id !in keep) stop(id)
        for (e in cands) {
            val r = readings[e.ref]
            val healthy = sessions[e.ref]?.isActive == true && r != null && now - r.t < 8000
            if (healthy) continue
            if (myId < e.ref && now - (lastOffer[e.ref] ?: 0) > 15000) { lastOffer[e.ref] = now; offer(e.ref) }
        }
    }

    private fun send(to: Int, kind: String, payload: JSONObject) {
        scope.launch { try { Api.call("uwb_send", JSONObject().put("to", to).put("kind", kind).put("payload", payload.toString())) } catch (e: Exception) { lastError = e.message } }
    }

    private fun offer(peer: Int) {
        val m = mgr ?: return
        scope.launch {
            try {
                stop(peer)
                val c = m.controllerSessionScope()
                pendingCtrl[peer] = c
                val ch = c.uwbComplexChannel
                val sid = Random.nextInt(1, Int.MAX_VALUE)
                send(peer, "and_ctrl", JSONObject()
                    .put("addr", Base64.encodeToString(c.localAddress.address, Base64.NO_WRAP))
                    .put("ch", ch.channel).put("pre", ch.preambleIndex).put("sid", sid))
                pendingSid[peer] = sid
            } catch (e: Throwable) { lastError = "UWB：" + (e.message ?: e.javaClass.simpleName) }
        }
    }
    private val pendingSid = HashMap<Int, Int>()

    fun receive(from: Int, kind: String, payload: String) {
        val m = mgr ?: return
        val j = try { JSONObject(payload) } catch (e: Exception) { return }
        when (kind) {
            "and_ctrl" -> scope.launch {
                try {
                    stop(from)
                    val c = m.controleeSessionScope()
                    send(from, "and_addr", JSONObject().put("addr", Base64.encodeToString(c.localAddress.address, Base64.NO_WRAP)))
                    val peerAddr = UwbAddress(Base64.decode(j.getString("addr"), Base64.NO_WRAP))
                    start(from, c, peerAddr, UwbComplexChannel(j.getInt("ch"), j.getInt("pre")), j.getInt("sid"))
                } catch (e: Throwable) { lastError = "UWB：" + (e.message ?: e.javaClass.simpleName) }
            }
            "and_addr" -> {
                val c = pendingCtrl.remove(from) ?: return
                val sid = pendingSid.remove(from) ?: return
                val peerAddr = UwbAddress(Base64.decode(j.getString("addr"), Base64.NO_WRAP))
                start(from, c, peerAddr, c.uwbComplexChannel, sid)
            }
            "reset" -> stop(from)
        }
    }

    private fun start(peer: Int, s: UwbClientSessionScope, peerAddr: UwbAddress, ch: UwbComplexChannel, sid: Int) {
        val params = RangingParameters(
            uwbConfigType = RangingParameters.CONFIG_UNICAST_DS_TWR,
            sessionId = sid,
            subSessionId = 0,
            sessionKeyInfo = byteArrayOf(0x47, 0x4F, 0x4C, 0x44, 0x45, 0x4E, 0x45, 0x59),   // 靜態 STS（測試版）
            subSessionKeyInfo = null,
            complexChannel = ch,
            peerDevices = listOf(UwbDevice(peerAddr)),
            updateRateType = RangingParameters.RANGING_UPDATE_RATE_FREQUENT,
        )
        sessions[peer]?.cancel()
        sessions[peer] = scope.launch {
            try {
                s.prepareSession(params).collect { r ->
                    when (r) {
                        is RangingResult.RangingResultPosition -> {
                            val p = r.position
                            readings[peer] = UwbReading(p.distance?.value?.toDouble(), p.azimuth?.value?.toDouble(), p.elevation?.value?.toDouble(), System.currentTimeMillis())
                        }
                        is RangingResult.RangingResultPeerDisconnected -> readings.remove(peer)
                        else -> {}
                    }
                }
            } catch (e: CancellationException) { throw e } catch (e: Throwable) { lastError = "UWB 測距：" + (e.message ?: e.javaClass.simpleName) }
        }
    }

    fun stop(peer: Int) { sessions.remove(peer)?.cancel(); readings.remove(peer); pendingCtrl.remove(peer) }
    fun stopAll() { sessions.keys.toList().forEach { stop(it) } }

    companion object {
        fun permissionNeeded(ctx: Context) = ctx.packageManager.hasSystemFeature("android.hardware.uwb") &&
            ctx.checkSelfPermission("android.permission.UWB_RANGING") != PackageManager.PERMISSION_GRANTED
    }
}
