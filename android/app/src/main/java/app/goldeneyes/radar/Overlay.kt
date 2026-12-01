// 黃金瞳 Android：氣泡繪製層（Canvas）——尾巴指向人物頭頂、近大遠小、防重疊、可點擊
package app.goldeneyes.radar

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.*
import android.view.MotionEvent
import android.view.View
import kotlin.math.*

class BubbleOverlay(ctx: Context) : View(ctx) {
    private val dp = resources.displayMetrics.density
    var onTap: ((Entity) -> Unit)? = null
    var topLimit = 0f
    private var drawn: List<Pair<RectF, Entity>> = emptyList()
    private var places: List<Placement> = emptyList()
    private var boxes: List<RectF> = emptyList()
    private val lods = HashMap<String, Int>()

    private val card = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
    private val border = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val txt = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(25, 25, 25); typeface = Typeface.DEFAULT_BOLD }
    private val sub = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(90, 90, 90) }
    private val white = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; typeface = Typeface.DEFAULT_BOLD; textAlign = Paint.Align.CENTER }
    private val boxPaint = Paint().apply { style = Paint.Style.STROKE; color = Color.argb(200, 80, 220, 120); strokeWidth = 2 * dp }

    companion object {
        fun color(kind: String) = when (kind) {
            "vehicle" -> Color.rgb(31, 163, 163); "merchant" -> Color.rgb(224, 102, 79); "device" -> Color.rgb(92, 125, 250)
            "building" -> Color.rgb(140, 92, 245); "sos" -> Color.rgb(230, 56, 54); else -> Color.rgb(201, 151, 28)
        }
    }

    fun update(p: List<Placement>, b: List<RectF>) { places = p; boxes = b; invalidate() }

    private fun ellipsize(s: String, p: Paint, maxW: Float): String {
        if (p.measureText(s) <= maxW) return s
        var t = s; while (t.isNotEmpty() && p.measureText("$t…") > maxW) t = t.dropLast(1)
        return "$t…"
    }

    override fun onDraw(c: Canvas) {
        for (b in boxes) c.drawRect(b, boxPaint)
        data class It(val p: Placement, val r: RectF, val lod: Int, val sc: Float)
        val items = places.sortedBy { it.distance }.map { p ->
            val de = BubbleMath.effD(p.distance); val lod = BubbleMath.nextLod(de, lods[p.entity.id]); lods[p.entity.id] = lod
            val sc = BubbleMath.scale(de).toFloat()
            val w = (if (lod == 1) 250f else if (lod == 2) 170f else 46f) * sc * dp; val h = (if (lod == 3) 46f else 58f) * sc * dp
            It(p, RectF(p.point.x - w / 2, p.point.y - h - 10 * dp * sc, p.point.x + w / 2, p.point.y - 10 * dp * sc), lod, sc)
        }
        for (i in items.indices) for (j in 0 until i) if (RectF.intersects(items[i].r, items[j].r)) {
            val hh = items[i].r.height(); items[i].r.bottom = items[j].r.top - 4 * dp; items[i].r.top = items[i].r.bottom - hh
        }
        val hits = ArrayList<Pair<RectF, Entity>>()
        // 遠的先畫，近的蓋在上面
        for (it in items.reversed()) {
            val r = it.r; val e = it.p.entity; val m = it.p.method; val sc = it.sc
            if (r.top < topLimit) r.offset(0f, topLimit - r.top)
            if (r.left < 6 * dp) r.offset(6 * dp - r.left, 0f)
            if (r.right > width - 6 * dp) r.offset(width - 6 * dp - r.right, 0f)
            val alpha = (BubbleMath.opacity(BubbleMath.effD(it.p.distance)) * (if (m == PlaceMethod.GPS) 0.88 else 1.0) * 255).toInt()
            val col = color(e.kind)
            card.alpha = alpha
            border.color = col; border.alpha = alpha; border.strokeWidth = (if (m.verified) 3f else 2f) * dp
            val rad = if (it.lod == 3) r.height() / 2 else 16 * dp * sc
            // 尾巴：指向實際位置（人物頭頂）
            val tail = Path().apply {
                val tx = it.p.point.x.coerceIn(r.left + rad, r.right - rad)
                moveTo(tx - 8 * dp * sc, r.bottom - 1); lineTo(it.p.point.x, max(r.bottom + 2, it.p.point.y)); lineTo(tx + 8 * dp * sc, r.bottom - 1); close()
            }
            c.drawPath(tail, card); c.drawPath(tail, border)
            c.drawRoundRect(r, rad, rad, card); c.drawRoundRect(r, rad, rad, border)
            val av = 34 * dp * sc; val ax = if (it.lod == 3) r.centerX() else r.left + 6 * dp * sc + av / 2
            fill.color = col; fill.alpha = alpha
            c.drawCircle(ax, r.centerY(), av / 2, fill)
            white.textSize = 16 * dp * sc; white.alpha = alpha
            c.drawText(e.name.take(1), ax, r.centerY() + white.textSize * 0.36f, white)
            if (it.lod != 3) {
                val x = r.left + 46 * dp * sc; val maxW = r.right - x - 8 * dp * sc
                // 判定方式徽章
                val badgeTxt = m.label
                sub.textSize = 10 * dp * sc
                val bw = sub.measureText(badgeTxt) + 10 * dp * sc
                fill.color = if (m.verified) Color.rgb(28, 122, 59) else if (m == PlaceMethod.SINGLE) Color.rgb(255, 149, 0) else Color.GRAY; fill.alpha = alpha
                val br = RectF(r.right - bw - 6 * dp * sc, r.top + 6 * dp * sc, r.right - 6 * dp * sc, r.top + 20 * dp * sc)
                c.drawRoundRect(br, 7 * dp * sc, 7 * dp * sc, fill)
                white.textSize = 10 * dp * sc; c.drawText(badgeTxt, br.centerX(), br.bottom - 4 * dp * sc, white)
                txt.textSize = 15 * dp * sc; txt.alpha = alpha
                c.drawText(ellipsize(e.name, txt, maxW - bw - 4 * dp), x, r.top + 24 * dp * sc, txt)
                val floor = e.floorLabel?.let { "$it · " } ?: ""
                val dist = "${it.p.distance.roundToInt()}m"
                sub.textSize = 12 * dp * sc; sub.alpha = alpha
                c.drawText(ellipsize(if (it.lod == 1) "$floor$dist · ${e.text}" else "$floor$dist", sub, maxW), x, r.top + 44 * dp * sc, sub)
            }
            hits += RectF(r) to e
        }
        drawn = hits
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(ev: MotionEvent): Boolean {
        val hit = drawn.lastOrNull { it.first.contains(ev.x, ev.y) } ?: return false   // 沒點到氣泡 → 交給底下的元件
        if (ev.action == MotionEvent.ACTION_UP) { performClick(); onTap?.invoke(hit.second) }
        return true
    }
    override fun performClick(): Boolean { super.performClick(); return true }
}
