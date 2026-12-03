// 黃金瞳 Android：即時推播（WebSocket）——伺服器只送「叫醒」訊號，App 收到後立刻同步
package app.goldeneyes.radar

import android.os.Handler
import android.os.Looper
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import okhttp3.*
import org.json.JSONObject
import java.util.concurrent.TimeUnit

class PushClient(private val scope: CoroutineScope) {
    var onPoke: (() -> Unit)? = null
    /** App 之間的即時中繼（聲波測距協調） */
    var onRelay: ((Int, Map<String, Any?>) -> Unit)? = null
    var onRelayFail: ((Int) -> Unit)? = null
    /** 附近用戶移動狀態（m/s） */
    var onMove: ((Int, Double, String?) -> Unit)? = null
    @Volatile var connected = false; private set
    @Volatile var unavailable = false; private set
    private val client = OkHttpClient.Builder().pingInterval(25, TimeUnit.SECONDS).readTimeout(0, TimeUnit.MILLISECONDS).build()
    private var ws: WebSocket? = null
    private var stopped = true
    private var connecting = false
    private var backoff = 1000L
    private val main = Handler(Looper.getMainLooper())

    fun start() { stopped = false; connect() }
    fun stop() { stopped = true; connected = false; ws?.close(1001, null); ws = null; main.removeCallbacksAndMessages(null) }

    private fun retry(ms: Long) { main.postDelayed({ connect() }, ms) }

    fun sendJSON(o: JSONObject) { if (connected) ws?.send(o.toString()) }
    fun relay(to: Int, data: Map<String, Any>) { sendJSON(JSONObject().put("t", "relay").put("to", to).put("data", JSONObject(data))) }
    fun sendMove(speed: Double, cap: String) { sendJSON(JSONObject().put("t", "mv").put("sp", Math.round(speed * 100) / 100.0).put("c", cap)) }

    private fun connect() {
        if (stopped || ws != null || connecting) return
        connecting = true
        scope.launch {
            try {
                val d = Api.call("ws_ticket") as? JSONObject
                if (d == null || !d.has("url")) { unavailable = true; connecting = false; retry(300_000); return@launch }
                unavailable = false
                val req = Request.Builder().url(d.getString("url").replace("wss://", "https://").replace("ws://", "http://") + "?ticket=" + d.getString("ticket")).build()
                ws = client.newWebSocket(req, object : WebSocketListener() {
                    override fun onOpen(w: WebSocket, r: Response) { main.post { connected = true; backoff = 1000L } }
                    override fun onMessage(w: WebSocket, text: String) {
                        val j = try { JSONObject(text) } catch (e: Exception) { return }
                        val from = j.optInt("from")
                        when (j.optString("t")) {
                            "poke" -> main.post { onPoke?.invoke() }
                            "relay" -> j.optJSONObject("data")?.let { d ->
                                val m = HashMap<String, Any?>(); d.keys().forEach { k -> m[k] = d.opt(k) }
                                main.post { onRelay?.invoke(from, m) }
                            }
                            "relay_fail" -> { val to = j.optInt("to"); main.post { onRelayFail?.invoke(to) } }
                            "mv" -> { val sp = j.optDouble("sp", 0.0); val c = j.optString("c", "").ifEmpty { null }; main.post { onMove?.invoke(from, sp, c) } }
                        }
                    }
                    override fun onClosed(w: WebSocket, code: Int, reason: String) { lost(w) }
                    override fun onFailure(w: WebSocket, t: Throwable, r: Response?) { lost(w) }
                })
            } catch (e: Exception) { retry(backoff); backoff = minOf(30_000L, backoff * 2) }
            connecting = false
        }
    }
    private fun lost(w: WebSocket) {
        main.post {
            if (w === ws) {
                ws = null; connected = false
                retry(backoff); backoff = minOf(30_000L, backoff * 2)
            }
        }
    }
}
