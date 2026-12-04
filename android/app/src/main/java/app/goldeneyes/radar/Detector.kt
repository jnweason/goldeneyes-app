// 黃金瞳 Android：人車偵測 ＋ GE-Track 即時追蹤（v1.4，與 iOS 同一套方法）
//  ① 方向錨定：偵測到的框換算成「世界方向」，之後每一幀用當下的手機朝向重新投影 → 轉動手機時標籤立即跟上
//  ② 運動預測：α-β 濾波估計目標角速度，兩次偵測之間依速度推算位置
//  ③ 多目標配對：預測框重疊度＋中心距離＋衣著顏色特徵，最小成本配對，交錯時不換人
//  ④ 偵測頻率自動調整（附近沒人、靜止、發燙時降低）；優先使用 GPU
package app.goldeneyes.radar

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Matrix
import android.graphics.RectF
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.os.SystemClock
import androidx.camera.core.ImageProxy
import com.google.mediapipe.framework.image.BitmapImageBuilder
import com.google.mediapipe.tasks.core.BaseOptions
import com.google.mediapipe.tasks.vision.core.RunningMode
import com.google.mediapipe.tasks.vision.objectdetector.ObjectDetector
import kotlin.math.*

class PersonTrack(val id: Int, var rect: RectF, val cls: String) {
    var depth = 0.0
    var miss = 0
    var hits = 0
    val hist = ArrayDeque<Pair<Double, Double>>()   // (本機毫秒, 框中心 y ÷ 框高)
    // GE-Track
    var dir = DoubleArray(3)          // 框中心的世界方向（東、北、上，單位向量）
    var vel = DoubleArray(3)          // 方向變化速度（每秒）
    var detT = 0L                     // 最後偵測時間（uptime 毫秒）
    var lastSeen = 0L
    var w = 0f; var h = 0f            // 框大小（像素）
    var feat = FloatArray(0)          // 衣著顏色直方圖
}

class PersonDetector(ctx: Context) {
    private var det: ObjectDetector? = null
    var error: String? = null; private set
    var engine = "MediaPipe（人、汽車、機車、公車、卡車、腳踏車）"; private set
    @Volatile var lastPersons = 0; private set
    @Volatile var lastVehicles = 0; private set
    @Volatile var fps = 0.0; private set
    @Volatile var latencyMs = 0.0; private set
    /** 兩次偵測的最小間隔（毫秒），由雷達畫面依情況調整 */
    @Volatile var intervalMs = 100L
    /** 取得目前手機朝向（裝置→世界旋轉矩陣） */
    var rotProvider: (() -> FloatArray?)? = null
    private var lastRun = 0L
    @Volatile var tracks: Map<Int, PersonTrack> = emptyMap(); private set
    private val work = HashMap<Int, PersonTrack>()
    private var nextId = 1
    @Volatile var fView = 0.0; private set
    private var focalMm = 4.3f; private var sensorW = 5.6f
    var viewW = 1; var viewH = 1

    init {
        fun make(gpu: Boolean): ObjectDetector {
            val base = BaseOptions.builder().setModelAssetPath("efficientdet_lite0.tflite").build()
            val opts = ObjectDetector.ObjectDetectorOptions.builder().setBaseOptions(base)
                .setRunningMode(RunningMode.IMAGE).setMaxResults(15).setScoreThreshold(0.35f)
                .setCategoryAllowlist(listOf("person", "car", "truck", "bus", "motorcycle", "bicycle")).build()
            return ObjectDetector.createFromOptions(ctx, opts)
        }
        // 只用 CPU：GPU 模式必須在同一條執行緒建立與使用，否則會閃退；輸入影像已縮小，CPU 速度足夠
        try { det = make(false); engine = "MediaPipe（人、汽車、機車、公車、卡車、腳踏車）" } catch (e: Throwable) { error = "人車偵測無法啟動：" + (e.message ?: "") }
        try {
            val cm = ctx.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            for (id in cm.cameraIdList) {
                val c = cm.getCameraCharacteristics(id)
                if (c.get(CameraCharacteristics.LENS_FACING) != CameraCharacteristics.LENS_FACING_BACK) continue
                c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.firstOrNull()?.let { focalMm = it }
                c.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE)?.let { sensorW = it.width }
                break
            }
        } catch (_: Throwable) {}
    }

    private fun mapping(imgW: Int, imgH: Int): Triple<Float, Float, Float> {
        val s = max(viewW.toFloat() / imgW, viewH.toFloat() / imgH)
        val ox = (viewW - imgW * s) / 2; val oy = (viewH - imgH * s) / 2
        fView = (focalMm / sensorW * imgH * s).toDouble()
        return Triple(s, ox, oy)
    }
    fun ensureFocal() { if (fView <= 0 && viewW > 1) fView = viewW / 2.0 / tan(Math.toRadians(32.5)) }

    // 螢幕點 ↔ 世界方向（R：裝置→世界；裝置座標 x 右、y 上、z 朝向使用者）
    private fun toWorld(x: Float, y: Float, r: FloatArray): DoubleArray {
        val f = if (fView > 0) fView else viewW / 1.4
        val dx = (x - viewW / 2.0) / f; val dy = -(y - viewH / 2.0) / f
        val n = sqrt(dx * dx + dy * dy + 1)
        val a = dx / n; val b = dy / n; val c = -1.0 / n
        return doubleArrayOf(r[0] * a + r[1] * b + r[2] * c, r[3] * a + r[4] * b + r[5] * c, r[6] * a + r[7] * b + r[8] * c)
    }
    private fun toScreen(d: DoubleArray, r: FloatArray): Pair<Float, Float>? {
        val f = if (fView > 0) fView else viewW / 1.4
        val dx = r[0] * d[0] + r[3] * d[1] + r[6] * d[2]
        val dy = r[1] * d[0] + r[4] * d[1] + r[7] * d[2]
        val dz = r[2] * d[0] + r[5] * d[1] + r[8] * d[2]
        if (-dz < 0.1) return null
        return (viewW / 2.0 + f * dx / -dz).toFloat() to (viewH / 2.0 - f * dy / -dz).toFloat()
    }
    private fun predictedDir(t: PersonTrack, now: Long): DoubleArray {
        val dt = min(600L, max(0L, now - t.detT)) / 1000.0
        val p = DoubleArray(3) { t.dir[it] + t.vel[it] * dt }
        val n = sqrt(p[0] * p[0] + p[1] * p[1] + p[2] * p[2]); return DoubleArray(3) { p[it] / n }
    }
    private fun rectAt(t: PersonTrack, r: FloatArray, now: Long): RectF? {
        val c = toScreen(predictedDir(t, now), r) ?: return null
        return RectF(c.first - t.w / 2, c.second - t.h / 2, c.first + t.w / 2, c.second + t.h / 2)
    }

    private fun feature(bmp: Bitmap, r: RectF): FloatArray {
        val h = FloatArray(64); var n = 0f
        val x0 = r.left + r.width() * 0.2f; val x1 = r.right - r.width() * 0.2f
        val y0 = r.top + r.height() * 0.15f; val y1 = r.top + r.height() * 0.7f
        for (i in 0 until 12) for (j in 0 until 16) {
            val x = (x0 + (x1 - x0) * i / 11f).toInt(); val y = (y0 + (y1 - y0) * j / 15f).toInt()
            if (x < 0 || y < 0 || x >= bmp.width || y >= bmp.height) continue
            val c = bmp.getPixel(x, y)
            h[((c shr 22) and 3) * 16 + ((c shr 14) and 3) * 4 + ((c shr 6) and 3)] += 1f; n++
        }
        if (n > 0) for (k in h.indices) h[k] /= n
        return h
    }
    private fun featDist(a: FloatArray, b: FloatArray): Float {
        if (a.size != 64 || b.size != 64) return 0.5f
        var bc = 0f; for (i in 0 until 64) bc += sqrt(a[i] * b[i])
        return (1 - bc).coerceIn(0f, 1f)
    }

    fun process(img: ImageProxy) {
        val now = SystemClock.uptimeMillis()
        if (now - lastRun < intervalMs) { img.close(); return }      // 省電：依情況跳過影格
        val d = det
        val rot = rotProvider?.invoke()?.copyOf()
        try {
            val t0 = SystemClock.uptimeMillis()
            val rd = img.imageInfo.rotationDegrees
            var bmp: Bitmap = img.toBitmap()
            if (rd != 0) bmp = Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, Matrix().apply { postRotate(rd.toFloat()) }, true)
            val (s, ox, oy) = mapping(bmp.width, bmp.height)
            if (d == null || rot == null) return
            if (lastRun > 0) fps = 0.8 * fps + 0.2 * 1000.0 / max(1L, now - lastRun)
            lastRun = now
            val res = d.detect(BitmapImageBuilder(bmp).build())
            val dets = res.detections().mapNotNull {
                val name = it.categories().firstOrNull()?.categoryName() ?: "person"
                val bb = it.boundingBox()
                if (bb.height() < 8) null
                else Triple(RectF(bb.left * s + ox, bb.top * s + oy, bb.right * s + ox, bb.bottom * s + oy), if (name == "person") "person" else "vehicle", feature(bmp, bb))
            }
            latencyMs = 0.8 * latencyMs + 0.2 * (SystemClock.uptimeMillis() - t0)
            lastPersons = dets.count { it.second == "person" }; lastVehicles = dets.size - lastPersons
            update(dets, rot, now)
        } catch (e: Throwable) { error = "人車偵測錯誤：" + (e.message ?: "") } finally { img.close() }
    }

    private fun iou(a: RectF, b: RectF): Float {
        val ix = max(0f, min(a.right, b.right) - max(a.left, b.left)); val iy = max(0f, min(a.bottom, b.bottom) - max(a.top, b.top))
        val i = ix * iy; val u = a.width() * a.height() + b.width() * b.height() - i
        return if (u <= 0) 0f else i / u
    }

    private data class Pr(val cost: Float, val d: Int, val id: Int)

    @Synchronized private fun update(dets: List<Triple<RectF, String, FloatArray>>, rot: FloatArray, now: Long) {
        val tms = System.currentTimeMillis().toDouble()
        val pred = HashMap<Int, RectF>()
        for ((id, t) in work) rectAt(t, rot, now)?.let { pred[id] = it }
        val pairs = ArrayList<Pr>()
        for (i in dets.indices) {
            val (r, cls, feat) = dets[i]
            for ((id, t) in work) {
                if (t.cls != cls) continue
                val pr = pred[id] ?: continue
                val ov = iou(pr, r)
                val diag = max(40f, hypot(r.width(), r.height()))
                val cd = hypot(pr.centerX() - r.centerX(), pr.centerY() - r.centerY()) / diag
                val sz = abs(ln(max(1f, r.height()) / max(1f, pr.height())))
                if (ov < 0.05f && cd > 0.9f) continue
                val cost = (1 - ov) * 0.45f + min(cd, 1.5f) * 0.3f + min(sz, 1f) * 0.15f + featDist(t.feat, feat) * 0.5f
                if (cost < 0.85f) pairs += Pr(cost, i, id)
            }
        }
        pairs.sortBy { it.cost }
        val usedD = HashSet<Int>(); val usedT = HashSet<Int>(); val assign = HashMap<Int, Int>()
        for (p in pairs) if (p.d !in usedD && p.id !in usedT) { assign[p.d] = p.id; usedD += p.d; usedT += p.id }
        for (i in dets.indices) {
            val (r, cls, feat) = dets[i]
            val t = assign[i]?.let { work[it] } ?: PersonTrack(nextId++, r, cls).also { work[it.id] = it }
            val meas = toWorld(r.centerX(), r.centerY(), rot)
            if (t.hits == 0) { t.dir = meas; t.vel = DoubleArray(3) }
            else {
                val dt = (now - t.detT).coerceIn(30L, 1000L) / 1000.0
                val pp = DoubleArray(3) { t.dir[it] + t.vel[it] * dt }
                val res = DoubleArray(3) { meas[it] - pp[it] }
                val nd = DoubleArray(3) { pp[it] + res[it] * 0.65 }
                val nn = sqrt(nd[0] * nd[0] + nd[1] * nd[1] + nd[2] * nd[2])
                t.dir = DoubleArray(3) { nd[it] / nn }
                val ov = t.vel
                t.vel = DoubleArray(3) { (ov[it] + res[it] * 0.25 / dt).coerceIn(-1.5, 1.5) }
            }
            var dep = if (fView > 0) fView * (if (cls == "person") 1.65 else 1.5) / r.height() else 0.0
            // v1.5.5：腳底（框底部）的視線往下角度 → 假設手機離地約 1.35 m 算出水平距離（坐著、半身入鏡時比身高推算準）
            if (r.bottom < viewH * 0.97f) {
                val fd = toWorld(r.centerX(), r.bottom, rot)
                if (fd[2] < -0.2) {
                    val hd = 1.35 * sqrt(max(0.0, 1 - fd[2] * fd[2])) / -fd[2]
                    if (hd.isFinite() && hd in 0.3..30.0) dep = if (dep > 0) 0.6 * hd + 0.4 * dep else hd
                }
            }
            t.depth = if (t.hits == 0) dep else 0.7 * t.depth + 0.3 * dep
            t.w = if (t.hits == 0) r.width() else t.w * 0.5f + r.width() * 0.5f
            t.h = if (t.hits == 0) r.height() else t.h * 0.5f + r.height() * 0.5f
            val of = t.feat
            t.feat = if (of.size == 64) FloatArray(64) { of[it] * 0.8f + feat[it] * 0.2f } else feat
            t.rect = r; t.detT = now; t.lastSeen = now; t.hits++; t.miss = 0
            t.hist.addLast(tms to (r.centerY() / r.height()).toDouble())
            while (t.hist.isNotEmpty() && tms - t.hist.first().first > 6000) t.hist.removeFirst()
        }
        for (t in work.values) if (t.id !in usedT && t.detT < now) t.miss++
        work.values.removeAll { now - it.lastSeen > (if (it.hits >= 3) 1000 else 400) }
        tracks = HashMap(work)
    }

    /** 每幀呼叫：依目前手機朝向與目標速度更新框（標籤即時跟隨） */
    @Synchronized fun predict(rot: FloatArray?) {
        val r = rot ?: return
        val now = SystemClock.uptimeMillis()
        // v1.5.6：超過 1.2 秒沒被偵測到的框直接移除（人走出畫面、鏡頭轉開，標籤不殘留）
        if (work.values.removeAll { now - it.lastSeen > 1200 }) tracks = HashMap(work)
        for (t in work.values) if (t.hits > 0) rectAt(t, r, now)?.let { t.rect = it }
    }
    val anyMoving: Boolean get() = tracks.values.any { abs(it.vel[0]) + abs(it.vel[1]) + abs(it.vel[2]) > 0.15 }

    @Synchronized fun histOf(t: PersonTrack): List<Pair<Double, Double>> = t.hist.toList()

    companion object {
        /** 把框的 y 歷史重新取樣到「對方 4 秒動作資料」的同一時間軸（10 Hz × 40） */
        fun resample(hist: List<Pair<Double, Double>>, endT: Double): DoubleArray? {
            if (hist.size < 20) return null
            val start = endT - 3900
            if (hist.first().first > start + 300 || hist.last().first < endT - 300) return null
            val out = DoubleArray(Gait.N); var j = 0
            for (i in 0 until Gait.N) {
                val t = start + i * 100
                while (j < hist.size - 2 && hist[j + 1].first < t) j++
                val (t0, y0) = hist[j]; val (t1, y1) = hist[min(j + 1, hist.size - 1)]
                out[i] = if (t1 <= t0) y0 else y0 + (y1 - y0) * ((t - t0) / (t1 - t0)).coerceIn(0.0, 1.0)
            }
            return out
        }
    }
}
