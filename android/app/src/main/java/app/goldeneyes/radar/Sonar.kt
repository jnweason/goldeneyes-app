// 黃金瞳 Android：GE-Sonar 聲波雙向測距（v1.5，與 iOS 相同協定，可互相測距）
// A 發上掃頻（17.0–18.3 kHz）→ B 收到後發下掃頻（19.8–18.5 kHz）；兩邊各記錄自己麥克風收到兩個聲波的樣本位置
// 距離 = 聲速/2 × [(a2−a1) − (b2−b1)] / 取樣率 + 喇叭麥克風偏差。不需時鐘同步，手機在口袋或包包中也可。
// 隱私：聲音只在手機內做比對，不錄音、不上傳。
package app.goldeneyes.radar

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.*
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import kotlin.math.*

object FFT {
    /** 原地複數 FFT（長度須為 2 的次方） */
    fun transform(re: DoubleArray, im: DoubleArray, inverse: Boolean) {
        val n = re.size
        var j = 0
        for (i in 1 until n) {
            var bit = n shr 1
            while (j and bit != 0) { j = j xor bit; bit = bit shr 1 }
            j = j xor bit
            if (i < j) { var t = re[i]; re[i] = re[j]; re[j] = t; t = im[i]; im[i] = im[j]; im[j] = t }
        }
        var len = 2
        while (len <= n) {
            val ang = 2 * PI / len * (if (inverse) 1 else -1)
            val wr = cos(ang); val wi = sin(ang)
            var i = 0
            while (i < n) {
                var cr = 1.0; var ci = 0.0
                for (k in 0 until len / 2) {
                    val a = i + k; val b = a + len / 2
                    val xr = re[b] * cr - im[b] * ci; val xi = re[b] * ci + im[b] * cr
                    re[b] = re[a] - xr; im[b] = im[a] - xi; re[a] += xr; im[a] += xi
                    val ncr = cr * wr - ci * wi; ci = cr * wi + ci * wr; cr = ncr
                }
                i += len
            }
            len = len shl 1
        }
        if (inverse) { val inv = 1.0 / n; for (q in 0 until n) { re[q] = re[q] * inv; im[q] = im[q] * inv } }
    }
}

class SonarEngine private constructor(private val ctx: Context) {
    companion object {
        const val C = 343.0
        const val DUR = 0.03
        @Volatile private var inst: SonarEngine? = null
        fun get(ctx: Context): SonarEngine = inst ?: synchronized(this) { inst ?: SonarEngine(ctx.applicationContext).also { inst = it } }
    }
    val fs = 48000
    private val ringCap = fs * 3
    private val ring = FloatArray(ringCap)
    private var written = 0L
    private val lock = Any()
    @Volatile var running = false; private set
    var error: String? = null; private set
    private var rec: AudioRecord? = null
    private var reader: Thread? = null
    private var trUp: AudioTrack? = null
    private var trDn: AudioTrack? = null
    private val tUp = chirp(17000.0, 18300.0)
    private val tDn = chirp(19800.0, 18500.0)
    private val tmplCache = HashMap<String, Pair<DoubleArray, DoubleArray>>()

    private fun chirp(f0: Double, f1: Double): Pair<DoubleArray, DoubleArray> {
        val n = (DUR * fs).toInt(); val r = max(1, (n * 0.1).toInt())
        val re = DoubleArray(n); val im = DoubleArray(n)
        for (i in 0 until n) {
            val t = i.toDouble() / fs
            val ph = 2 * PI * (f0 * t + (f1 - f0) * t * t / (2 * DUR))
            val w = if (i < r) 0.5 - 0.5 * cos(PI * i / r) else if (i >= n - r) 0.5 - 0.5 * cos(PI * (n - 1 - i) / r) else 1.0
            re[i] = sin(ph) * w; im[i] = -cos(ph) * w
        }
        return re to im
    }

    @SuppressLint("MissingPermission")
    @Synchronized fun start(): Boolean {
        if (running) return true
        if (ctx.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) { error = "未允許麥克風權限"; return false }
        val minBuf = AudioRecord.getMinBufferSize(fs, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val sources = mutableListOf<Int>()
        if (Build.VERSION.SDK_INT >= 24) sources += MediaRecorder.AudioSource.UNPROCESSED   // 不經降噪濾波，高頻保留最完整
        sources += listOf(MediaRecorder.AudioSource.VOICE_RECOGNITION, MediaRecorder.AudioSource.MIC)
        var r: AudioRecord? = null
        for (s in sources) {
            try {
                val a = AudioRecord(s, fs, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, max(minBuf, 8192) * 2)
                if (a.state == AudioRecord.STATE_INITIALIZED) { r = a; break } else a.release()
            } catch (_: Throwable) {}
        }
        if (r == null) { error = "麥克風無法開啟"; return false }
        try { r.startRecording() } catch (e: Throwable) { error = "麥克風無法開始：${e.message}"; r.release(); return false }
        rec = r
        fun track(x: DoubleArray): AudioTrack {
            val pcm = ShortArray(x.size) { (x[it] * 0.95 * Short.MAX_VALUE).toInt().toShort() }
            val t = AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build())
                .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(fs).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setTransferMode(AudioTrack.MODE_STATIC).setBufferSizeInBytes(pcm.size * 2).build()
            t.write(pcm, 0, pcm.size)
            t.setVolume(1f)
            return t
        }
        try { trUp = track(tUp.first); trDn = track(tDn.first) } catch (e: Throwable) { error = "喇叭無法使用：${e.message}" }
        running = true; error = null
        reader = Thread({
            val buf = ShortArray(1024)
            while (running) {
                val n = try { r.read(buf, 0, buf.size) } catch (_: Throwable) { -1 }
                if (n <= 0) { if (n < 0) Thread.sleep(20); continue }
                synchronized(lock) {
                    var w = (written % ringCap).toInt()
                    for (i in 0 until n) { ring[w] = buf[i] / 32768f; w++; if (w == ringCap) w = 0 }
                    written += n
                }
            }
        }, "ge-sonar-rec").apply { priority = Thread.MAX_PRIORITY; start() }
        return true
    }

    @Synchronized fun stop() {
        if (!running) return
        running = false
        try { reader?.join(300) } catch (_: Throwable) {}
        try { rec?.stop() } catch (_: Throwable) {}
        rec?.release(); rec = null
        trUp?.release(); trDn?.release(); trUp = null; trDn = null
    }

    val now: Long get() = synchronized(lock) { written }

    fun emit(up: Boolean): Long {
        val at = now
        val t = (if (up) trUp else trDn) ?: return at
        try { t.stop(); t.reloadStaticData(); t.play() } catch (_: Throwable) {}
        return at
    }

    /** 在 [from, to) 範圍內找聲波：回傳開始位置（次樣本）或 null */
    fun detect(up: Boolean, from: Long, to: Long): Double? {
        val (tr, ti) = if (up) tUp else tDn
        val P = tr.size
        val seg: FloatArray; val start: Long
        synchronized(lock) {
            start = max(from, written - ringCap + 1)
            val end = min(to + P, written)
            if (end - start <= P * 2) return null
            val L = (end - start).toInt()
            seg = FloatArray(L)
            var r = (start % ringCap).toInt()
            for (i in 0 until L) { seg[i] = ring[r]; r++; if (r == ringCap) r = 0 }
        }
        val L = seg.size
        var N = 1; while (N < L + P) N = N shl 1
        val key = "$up/$N"
        val (Tr, Ti) = tmplCache.getOrPut(key) {
            val a = DoubleArray(N); val b = DoubleArray(N)
            for (i in 0 until P) { a[i] = tr[i]; b[i] = ti[i] }
            FFT.transform(a, b, false); a to b
        }
        val sr = DoubleArray(N); val si = DoubleArray(N)
        for (i in 0 until L) sr[i] = seg[i].toDouble()
        FFT.transform(sr, si, false)
        // 相關 = IFFT(S × conj(T))
        for (k in 0 until N) {
            val ar = sr[k]; val ai = si[k]; val br = Tr[k]; val bi = -Ti[k]
            sr[k] = ar * br - ai * bi; si[k] = ar * bi + ai * br
        }
        FFT.transform(sr, si, true)
        val M0 = L - P + 1
        val env = DoubleArray(M0) { sqrt(sr[it] * sr[it] + si[it] * si[it]) }
        var M = 0.0; var k = 0
        for (i in 0 until M0) if (env[i] > M) { M = env[i]; k = i }
        val med = max(1e-12, env.copyOf().also { it.sort() }[M0 / 2])
        if (M / med < 10) return null
        val th = max(0.25 * M, 8 * med)
        var j = k
        val lo = max(1, k - (0.06 * fs).toInt())
        for (i in lo..k) { if (env[i] >= th && env[i] >= env[i - 1] && (i + 1 >= M0 || env[i] >= env[i + 1])) { j = i; break } }
        var d = 0.0
        if (j in 1 until M0 - 1) {
            val a = env[j - 1]; val b = env[j]; val c = env[j + 1]; val den = a - 2 * b + c
            if (abs(den) > 1e-12) d = (0.5 * (a - c) / den).coerceIn(-0.5, 0.5)
        }
        return start + j + d
    }
}

/** 測距協調（經即時推播中繼）：與 iOS 版協定相同 */
class SonarLink(private val eng: SonarEngine) {
    var send: ((Int, Map<String, Any>) -> Unit)? = null
    var onRange: ((Int, Double) -> Unit)? = null
    var onFail: ((Int) -> Unit)? = null
    @Volatile var busy = false; private set
    private val th = HandlerThread("ge-sonar").apply { start() }
    private val h = Handler(th.looper)
    private val main = Handler(Looper.getMainLooper())
    private class Cur(val peer: Int, val sid: Int) { var emitted = 0L; var a1: Double? = null; var a2: Double? = null; var dB: Double? = null }
    private var cur: Cur? = null
    private var serving: Int? = null
    var ok = 0; var fail = 0; var served = 0
    /** 每位對象最近一次失敗的原因（診斷用） */
    val lastFail = HashMap<Int, String>()

    /** 等自己發出的聲波出現在麥克風資料中（喇叭輸出延遲每支手機不同，輪詢直到找到） */
    fun awaitOwn(up: Boolean, e: Long, done: (Double?) -> Unit) {
        val fs = eng.fs; val until = System.currentTimeMillis() + 1000
        fun step() {
            h.postDelayed({
                val now = eng.now
                val r = if (now > e + (0.08 * fs).toLong()) eng.detect(up, e - (0.05 * fs).toLong(), min(now - (0.04 * fs).toLong(), e + (0.7 * fs).toLong())) else null
                if (r != null && r < now - 0.045 * fs) done(r)
                else if (System.currentTimeMillis() > until || now > e + fs) done(null)
                else step()
            }, 40)
        }
        step()
    }

    fun range(peer: Int) {
        if (busy || !eng.running) return
        busy = true
        val sid = (1..999_999).random()
        cur = Cur(peer, sid)
        send?.invoke(peer, mapOf("k" to "sq", "sid" to sid))
        main.postDelayed({ val c = cur; if (c != null && c.sid == sid && c.emitted == 0L) finish(false, "對方沒有回覆（對方 App 未開啟、版本太舊或沒有即時推播）") }, 700)
    }
    private fun finish(success: Boolean, why: String = "") { val c = cur; if (c != null && !success) { fail++; lastFail[c.peer] = why; onFail?.invoke(c.peer) }; cur = null; busy = false }
    private fun tryCompute() {
        val c = cur ?: return
        val a1 = c.a1 ?: return; val a2 = c.a2 ?: return; val dB = c.dB ?: return
        val d = SonarEngine.C / 2 * ((a2 - a1) - dB) / eng.fs + 0.13
        if (d > 0.05 && d < 60) { ok++; lastFail.remove(c.peer); cur = null; busy = false; onRange?.invoke(c.peer, max(0.1, d)) } else finish(false, "計算結果異常（${"%.2f".format(d)} m）")
    }

    /** 收到中繼訊息（主執行緒） */
    fun handle(from: Int, data: Map<String, Any?>) {
        val k = data["k"] as? String ?: return
        val sid = (data["sid"] as? Number)?.toInt() ?: return
        when (k) {
            "sq" -> respond(from, sid)
            "sr" -> {
                val c = cur ?: return
                if (c.sid != sid || c.peer != from) return
                if ((data["ok"] as? Number)?.toInt() != 1) { finish(false, (data["why"] as? String)?.let { "對方無法回應：$it" } ?: "對方忙碌或麥克風未啟動"); return }
                val e = eng.emit(true); c.emitted = e
                awaitOwn(true, e) { a1 ->
                    main.post {
                        if (cur !== c) return@post
                        if (a1 == null) { finish(false, "自己的麥克風沒聽到自己的聲波（喇叭被遮住或音量被系統限制）"); return@post }
                        c.a1 = a1; poll(c, a1, System.currentTimeMillis() + 1500)
                    }
                }
            }
            "sx" -> {
                val c = cur ?: return
                if (c.sid != sid || c.peer != from) return
                val d = (data["d"] as? Number)?.toDouble() ?: run { finish(false, (data["why"] as? String)?.let { "對方：$it" } ?: "對方沒聽到我的聲波"); return }
                c.dB = d; tryCompute()
            }
        }
    }
    private fun poll(c: Cur, a1: Double, deadline: Long) {
        val fs = eng.fs
        h.postDelayed({
            val now = eng.now
            val minStart = a1.toLong() + (0.035 * fs).toLong()
            val from = max(minStart, now - (0.35 * fs).toLong())
            val r = eng.detect(false, from, now - (0.04 * fs).toLong())
            val valid = r != null && r < now - 0.045 * fs && (from == minStart || r - from > 0.065 * fs)
            main.post {
                if (cur !== c) return@post
                if (valid) { c.a2 = r; tryCompute(); return@post }
                if (System.currentTimeMillis() > deadline) { finish(false, "沒聽到對方的回應聲波"); return@post }
                poll(c, a1, deadline)
            }
        }, 60)
    }
    private fun respond(peer: Int, sid: Int) {
        if (!eng.running || busy || serving != null) { send?.invoke(peer, mapOf("k" to "sr", "sid" to sid, "ok" to 0, "why" to (if (!eng.running) (eng.error ?: "麥克風未啟動") else "正在與其他人測距"))); return }
        serving = sid
        val fs = eng.fs
        val start = eng.now - (0.06 * fs).toLong()
        send?.invoke(peer, mapOf("k" to "sr", "sid" to sid, "ok" to 1))
        val deadline = System.currentTimeMillis() + 1500
        fun step() {
            h.postDelayed({
                val now = eng.now
                val from = max(start, now - (0.35 * fs).toLong())
                val b1 = eng.detect(true, from, now - (0.04 * fs).toLong())
                if (b1 != null && b1 < now - 0.045 * fs && (from == start || b1 - from > 0.065 * fs)) {
                    main.post {
                        val e = eng.emit(false)
                        awaitOwn(false, e) { b2 ->
                            main.post {
                                if (b2 != null) { send?.invoke(peer, mapOf("k" to "sx", "sid" to sid, "d" to (b2 - b1))); served++ }
                                else send?.invoke(peer, mapOf("k" to "sx", "sid" to sid, "why" to "麥克風沒聽到自己的回應聲波"))
                                serving = null
                            }
                        }
                    }
                    return@postDelayed
                }
                if (System.currentTimeMillis() > deadline) { main.post { send?.invoke(peer, mapOf("k" to "sx", "sid" to sid, "why" to "沒聽到你的聲波")); serving = null }; return@postDelayed }
                step()
            }, 50)
        }
        step()
    }
}
