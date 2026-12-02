// 黃金瞳 Android：裝置端人物偵測（MediaPipe EfficientDet-Lite0，免費可商用）＋框追蹤＋步態歷史
package app.goldeneyes.radar

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Matrix
import android.graphics.RectF
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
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
}

class PersonDetector(ctx: Context) {
    private var det: ObjectDetector? = null
    var error: String? = null; private set
    var engine = "MediaPipe（人、汽車、機車、公車、卡車、腳踏車）"; private set
    @Volatile var lastPersons = 0; private set
    @Volatile var lastVehicles = 0; private set
    @Volatile var fps = 0.0; private set
    private var lastT = 0L
    @Volatile var tracks: Map<Int, PersonTrack> = emptyMap(); private set
    private val work = HashMap<Int, PersonTrack>()
    private var nextId = 1
    /** 畫面上的焦距（像素）：用於 GPS／UWB 投影與人物距離估計 */
    @Volatile var fView = 0.0; private set
    private var focalMm = 4.3f; private var sensorW = 5.6f; private var sensorH = 4.2f
    var viewW = 1; var viewH = 1

    init {
        try {
            val opts = ObjectDetector.ObjectDetectorOptions.builder()
                .setBaseOptions(BaseOptions.builder().setModelAssetPath("efficientdet_lite0.tflite").build())
                .setRunningMode(RunningMode.VIDEO).setMaxResults(8).setScoreThreshold(0.38f)
                .setCategoryAllowlist(listOf("person", "car", "truck", "bus", "motorcycle", "bicycle")).build()
            det = ObjectDetector.createFromOptions(ctx, opts)
        } catch (e: Throwable) { error = "人物偵測無法啟動：" + (e.message ?: "") }
        try {
            val cm = ctx.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            for (id in cm.cameraIdList) {
                val c = cm.getCameraCharacteristics(id)
                if (c.get(CameraCharacteristics.LENS_FACING) != CameraCharacteristics.LENS_FACING_BACK) continue
                c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.firstOrNull()?.let { focalMm = it }
                c.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE)?.let { sensorW = it.width; sensorH = it.height }
                break
            }
        } catch (_: Throwable) {}
    }

    /** 由相機（直式）影像尺寸推得畫面焦距；PreviewView 預設 FILL_CENTER */
    private fun mapping(imgW: Int, imgH: Int): Triple<Float, Float, Float> {
        val s = max(viewW.toFloat() / imgW, viewH.toFloat() / imgH)
        val ox = (viewW - imgW * s) / 2; val oy = (viewH - imgH * s) / 2
        // 直式：影像高 ↔ 感光元件長邊（sensorW）
        fView = (focalMm / sensorW * imgH * s).toDouble()
        return Triple(s, ox, oy)
    }

    /** 尚未取得影像時的預設焦距（約 65° 水平視角） */
    fun ensureFocal() { if (fView <= 0 && viewW > 1) fView = viewW / 2.0 / tan(Math.toRadians(32.5)) }

    fun process(img: ImageProxy) {
        val d = det
        try {
            val rot = img.imageInfo.rotationDegrees
            var bmp: Bitmap = img.toBitmap()
            if (rot != 0) bmp = Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, Matrix().apply { postRotate(rot.toFloat()) }, true)
            val (s, ox, oy) = mapping(bmp.width, bmp.height)
            if (d == null) return
            val res = d.detectForVideo(BitmapImageBuilder(bmp).build(), System.currentTimeMillis())
            val boxes = res.detections().map {
                val name = it.categories().firstOrNull()?.categoryName() ?: "person"
                RectF(it.boundingBox().left * s + ox, it.boundingBox().top * s + oy, it.boundingBox().right * s + ox, it.boundingBox().bottom * s + oy) to (if (name == "person") "person" else "vehicle")
            }.filter { it.first.height() > 24 }
            val now = System.currentTimeMillis(); if (lastT > 0) fps = 0.8 * fps + 0.2 * 1000.0 / maxOf(1L, now - lastT); lastT = now
            lastPersons = boxes.count { it.second == "person" }; lastVehicles = boxes.size - lastPersons
            update(boxes)
        } catch (e: Throwable) { error = "人物偵測錯誤：" + (e.message ?: "") } finally { img.close() }
    }

    private fun iou(a: RectF, b: RectF): Float {
        val ix = max(0f, min(a.right, b.right) - max(a.left, b.left)); val iy = max(0f, min(a.bottom, b.bottom) - max(a.top, b.top))
        val i = ix * iy; val u = a.width() * a.height() + b.width() * b.height() - i
        return if (u <= 0) 0f else i / u
    }

    @Synchronized private fun update(boxes: List<Pair<RectF, String>>) {
        val now = System.currentTimeMillis().toDouble()
        val used = HashSet<Int>()
        for ((b, cls) in boxes) {
            var best: PersonTrack? = null; var bi = 0.2f
            for (t in work.values) if (t.id !in used && t.cls == cls) { val v = iou(t.rect, b); if (v > bi) { bi = v; best = t } }
            val t = best ?: PersonTrack(nextId++, b, cls).also { work[it.id] = it }
            used += t.id; t.miss = 0; t.hits++
            t.rect = if (best != null) RectF(0.5f * t.rect.left + 0.5f * b.left, 0.5f * t.rect.top + 0.5f * b.top, 0.5f * t.rect.right + 0.5f * b.right, 0.5f * t.rect.bottom + 0.5f * b.bottom) else b
            // 人物框高 → 距離（假設身高 1.65 m；坐著或被切到時會偏遠，只用於過濾不合理配對）
            val dep = if (fView > 0) fView * (if (cls == "person") 1.65 else 1.5) / b.height() else 0.0
            t.depth = if (t.depth == 0.0) dep else 0.7 * t.depth + 0.3 * dep
            t.hist.addLast(now to (b.centerY() / b.height()).toDouble())   // 用原始框（未平滑）保留步態訊號
            while (t.hist.isNotEmpty() && now - t.hist.first().first > 6000) t.hist.removeFirst()
        }
        for (t in work.values.toList()) if (t.id !in used) { t.miss++; if (t.miss > 6) work.remove(t.id) }
        tracks = work.filter { it.value.miss <= 2 }.mapValues { it.value }
    }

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
