// 黃金瞳 Android：浮動標籤層（圓點＋名稱＋訊息）與 SOS 按住按鈕
// 好友：黃色閃爍圓點；非好友、店家：蒂芬妮綠；求救：紅色快閃
package app.goldeneyes.radar

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.*
import android.os.SystemClock
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import kotlin.math.*

class BubbleOverlay(ctx: Context) : View(ctx) {
    private val dp = resources.displayMetrics.density
    var onTap: ((Entity) -> Unit)? = null
    var topLimit = 0f
    var debug = false
    private var drawn: List<Pair<RectF, Entity>> = emptyList()
    private var places: List<Placement> = emptyList()
    private var boxes: List<Pair<RectF, String>> = emptyList()

    private val name = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; typeface = Typeface.DEFAULT_BOLD; textAlign = Paint.Align.LEFT }
    private val msg = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; textAlign = Paint.Align.CENTER; typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
    private val dbg = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(150, 255, 180); textAlign = Paint.Align.CENTER; typeface = Typeface.MONOSPACE }
    private val dot = Paint(Paint.ANTI_ALIAS_FLAG)
    private val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; color = Color.argb(115, 255, 255, 255) }
    private val boxPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 2f }

    companion object {
        val TIFFANY = Color.rgb(10, 186, 181)
        val YELLOW = Color.rgb(255, 212, 0)
        val SOS = Color.rgb(255, 59, 48)
        fun dotColor(e: Entity) = if (e.kind == "sos") SOS else if (e.isFriend) YELLOW else TIFFANY
        fun color(kind: String) = when (kind) {
            "vehicle" -> Color.rgb(31, 163, 163); "merchant" -> Color.rgb(224, 102, 79); "device" -> Color.rgb(92, 125, 250)
            "building" -> Color.rgb(140, 92, 245); "sos" -> SOS; else -> Color.rgb(201, 151, 28)
        }
    }

    init {
        boxPaint.strokeWidth = 2 * dp
        listOf(name, msg, dbg).forEach { it.setShadowLayer(3.5f * dp, 0f, 1f * dp, Color.argb(240, 0, 0, 0)) }
        setLayerType(LAYER_TYPE_SOFTWARE, null)   // 文字陰影
    }

    private val smooth = HashMap<String, PointF>()
    /** 輕微平滑標籤位置（消除抖動），大幅移動時直接跳過去 */
    fun update(p: List<Placement>, b: List<Pair<RectF, String>>) {
        val keep = HashSet<String>()
        places = p.map { pl ->
            keep += pl.entity.id
            val prev = smooth[pl.entity.id]
            val n = if (prev == null || hypot(pl.point.x - prev.x, pl.point.y - prev.y) > 90 * dp) PointF(pl.point.x, pl.point.y)
                    else PointF(prev.x + (pl.point.x - prev.x) * 0.6f, prev.y + (pl.point.y - prev.y) * 0.6f)
            smooth[pl.entity.id] = n
            pl.copy(point = n)
        }
        smooth.keys.retainAll(keep)
        boxes = b; invalidate()
    }

    private fun ellipsize(s: String, p: Paint, maxW: Float): String {
        if (p.measureText(s) <= maxW) return s
        var t = s; while (t.isNotEmpty() && p.measureText("$t…") > maxW) t = t.dropLast(1)
        return "$t…"
    }

    override fun onDraw(c: Canvas) {
        for ((b, cls) in boxes) { boxPaint.color = if (cls == "person") Color.argb(210, 120, 230, 150) else Color.argb(210, 120, 190, 255); c.drawRoundRect(b, 6 * dp, 6 * dp, boxPaint) }
        val t = SystemClock.uptimeMillis()
        data class It(val p: Placement, val r: RectF, val sc: Float, val nm: String, val ms: String?, val dg: String?)
        val items = places.sortedBy { it.distance }.map { p ->
            val sc = (1.2 - 0.12 * log10(max(1.0, p.distance))).coerceIn(0.85, 1.2).toFloat()
            name.textSize = 19 * dp * sc; msg.textSize = 14 * dp * sc; dbg.textSize = 10 * dp * sc
            val nm = ellipsize(p.entity.name, name, 220 * dp)
            val m = p.entity.bubbleMessage.takeIf { it.isNotEmpty() }?.let { ellipsize("<$it>", msg, 270 * dp * sc) }
            val dg = if (debug) "${p.method.label} · ${"%.1f".format(p.distance)}m" else null
            val w = max(name.measureText(nm) + 18 * dp * sc, m?.let { msg.measureText(it) } ?: 0f) + 12 * dp
            val h = name.textSize * 1.25f + (if (m != null) msg.textSize * 1.3f else 0f) + (if (dg != null) dbg.textSize * 1.4f else 0f) + 6 * dp
            It(p, RectF(p.point.x - w / 2, p.point.y - h, p.point.x + w / 2, p.point.y), sc, nm, m, dg)
        }
        for (i in items.indices) for (j in 0 until i) if (RectF.intersects(items[i].r, items[j].r)) {
            val hh = items[i].r.height(); items[i].r.bottom = items[j].r.top - 2 * dp; items[i].r.top = items[i].r.bottom - hh
        }
        val hits = ArrayList<Pair<RectF, Entity>>()
        for (it in items.reversed()) {
            val r = it.r; val e = it.p.entity; val sc = it.sc
            if (r.top < topLimit) r.offset(0f, topLimit - r.top)
            if (r.left < 4 * dp) r.offset(4 * dp - r.left, 0f)
            if (r.right > width - 4 * dp) r.offset(width - 4 * dp - r.right, 0f)
            name.textSize = 19 * dp * sc; msg.textSize = 14 * dp * sc; dbg.textSize = 10 * dp * sc
            val alpha = if (it.p.method == PlaceMethod.GPS) 235 else 255
            name.alpha = alpha; msg.alpha = alpha
            val rowW = name.measureText(it.nm) + 18 * dp * sc
            val x0 = r.centerX() - rowW / 2
            val baseY = r.top + 3 * dp + name.textSize
            // 圓點（好友／求救閃爍）
            val blink = e.isFriend || e.kind == "sos"
            val period = if (e.kind == "sos") 600.0 else 1100.0
            val a = if (blink) (0.2 + 0.8 * (0.5 + 0.5 * cos(2 * PI * (t % period.toLong()) / period))).toFloat() else 1f
            val col = dotColor(e)
            val rad = 5.5f * dp * sc; val cx = x0 + rad; val cy = baseY - name.textSize * 0.36f
            dot.color = col; dot.alpha = (255 * a).toInt()
            dot.setShadowLayer(5 * dp, 0f, 0f, col)
            c.drawCircle(cx, cy, rad, dot)
            ring.strokeWidth = 1.5f * dp; ring.alpha = (115 * a).toInt(); c.drawCircle(cx, cy, rad, ring)
            c.drawText(it.nm, x0 + 18 * dp * sc, baseY, name)
            var y = baseY
            it.ms?.let { m -> y += msg.textSize * 1.3f; c.drawText(m, r.centerX(), y, msg) }
            it.dg?.let { d -> y += dbg.textSize * 1.4f; c.drawText(d, r.centerX(), y, dbg) }
            hits += RectF(r).apply { inset(-8 * dp, -8 * dp) } to e
        }
        drawn = hits
        if (places.any { it.entity.isFriend || it.entity.kind == "sos" }) postInvalidateOnAnimation()
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(ev: MotionEvent): Boolean {
        val hit = drawn.lastOrNull { it.first.contains(ev.x, ev.y) } ?: return false
        if (ev.action == MotionEvent.ACTION_UP) { performClick(); onTap?.invoke(hit.second) }
        return true
    }
    override fun performClick(): Boolean { super.performClick(); return true }
}

/** SOS：觸碰立即擴散波紋與倒數，連續按住 3 秒啟動 */
class SosHoldButton(ctx: Context) : View(ctx) {
    private val dp = resources.displayMetrics.density
    var onFire: (() -> Unit)? = null
    var onTap: (() -> Unit)? = null
    private val holdMs = 3000L
    private var start = 0L
    private var holding = false
    private var lastTick = 0
    private val ripples = ArrayList<Long>()
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(230, 56, 54) }
    private val border = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; color = Color.WHITE }
    private val prog = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; color = Color.WHITE; strokeCap = Paint.Cap.ROUND }
    private val track = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; color = Color.argb(70, 255, 255, 255) }
    private val rip = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; color = Color.rgb(255, 90, 80) }
    private val ripFill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(255, 80, 70) }
    private val txt = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; typeface = Typeface.DEFAULT_BOLD; textAlign = Paint.Align.CENTER }

    init { contentDescription = "緊急求救，按住三秒"; isHapticFeedbackEnabled = true }

    override fun onDraw(c: Canvas) {
        val now = SystemClock.uptimeMillis()
        val cx = width / 2f; val cy = height / 2f
        val base = min(width, height) / 2f / 1.9f        // 按鈕半徑（外圍留給波紋）
        // 波紋
        ripples.removeAll { now - it > 1000 }
        for (t0 in ripples) {
            val k = (now - t0) / 1000f
            val rr = base * (1 + 0.9f * k)
            rip.alpha = (230 * (1 - k)).toInt(); rip.strokeWidth = 3 * dp
            ripFill.alpha = (60 * (1 - k)).toInt()
            c.drawCircle(cx, cy, rr, ripFill); c.drawCircle(cx, cy, rr, rip)
        }
        val p = if (holding) min(1f, (now - start) / holdMs.toFloat()) else 0f
        val sc = if (holding) 1.1f else 1f
        val r = base * sc
        c.drawCircle(cx, cy, r, fill)
        border.strokeWidth = 3 * dp; c.drawCircle(cx, cy, r, border)
        prog.strokeWidth = 5 * dp; track.strokeWidth = 5 * dp
        val ar = RectF(cx - r + 7 * dp, cy - r + 7 * dp, cx + r - 7 * dp, cy + r - 7 * dp)
        if (holding) { c.drawArc(ar, 0f, 360f, false, track); c.drawArc(ar, -90f, 360f * p, false, prog) }
        txt.textSize = (if (holding) 24f else 18f) * dp
        val label = if (holding && p < 1) "${max(1, ceil((holdMs * (1 - p)) / 1000.0).toInt())}" else "SOS"
        c.drawText(label, cx, cy + txt.textSize * 0.36f, txt)
        if (holding) {
            if (ripples.isEmpty() || now - ripples.last() > 420) ripples += now
            val sec = ((now - start) / 1000).toInt()
            if (sec > lastTick && p < 1) { lastTick = sec; performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY) }
            if (p >= 1) { holding = false; performHapticFeedback(HapticFeedbackConstants.LONG_PRESS); onFire?.invoke() }
        }
        if (holding || ripples.isNotEmpty()) postInvalidateOnAnimation()
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(ev: MotionEvent): Boolean {
        val cx = width / 2f; val cy = height / 2f; val base = min(width, height) / 2f / 1.9f
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                if (hypot(ev.x - cx, ev.y - cy) > base + 16 * dp) return false
                parent?.requestDisallowInterceptTouchEvent(true)
                holding = true; start = SystemClock.uptimeMillis(); lastTick = 0
                ripples += start; performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY); invalidate()
            }
            MotionEvent.ACTION_UP -> {
                if (holding) { holding = false; if (SystemClock.uptimeMillis() - start < holdMs) onTap?.invoke() }
                performClick(); invalidate()
            }
            MotionEvent.ACTION_CANCEL -> { holding = false; invalidate() }
        }
        return true
    }
    override fun performClick(): Boolean { super.performClick(); return true }
}
