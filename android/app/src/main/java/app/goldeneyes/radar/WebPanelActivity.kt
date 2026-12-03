// 黃金瞳 Android：面板（嵌入網頁介面：登入、聊天、店家、救援、個人設定…與網頁版同一套）
package app.goldeneyes.radar

import android.annotation.SuppressLint
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Message
import android.webkit.*
import androidx.activity.OnBackPressedCallback
import androidx.appcompat.app.AppCompatActivity
import org.json.JSONObject
import java.net.URLEncoder

class WebPanelActivity : AppCompatActivity() {
    private lateinit var web: WebView
    private var panel = "me"
    private var nearSwitch: androidx.appcompat.widget.SwitchCompat? = null

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Config.init(this)
        panel = intent.getStringExtra("panel") ?: "me"
        web = WebView(this)
        web.settings.javaScriptEnabled = true
        web.settings.domStorageEnabled = true
        web.settings.cacheMode = android.webkit.WebSettings.LOAD_DEFAULT   // 靜態檔案使用快取（伺服器已設定 30 天）
        web.settings.mediaPlaybackRequiresUserGesture = false
        web.settings.setSupportMultipleWindows(true)
        web.setBackgroundColor(0xFFFAF7F0.toInt())
        web.addJavascriptInterface(Bridge(), "GEAndroid")
        web.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(v: WebView, r: WebResourceRequest): Boolean {
                val u = r.url
                if (u.scheme in listOf("http", "https") && u.host == Uri.parse(Config.server).host) return false
                try { startActivity(Intent(Intent.ACTION_VIEW, u)) } catch (_: Exception) {}
                return true
            }
        }
        web.webChromeClient = object : WebChromeClient() {
            override fun onPermissionRequest(req: PermissionRequest) { runOnUiThread { req.grant(req.resources) } }
            override fun onGeolocationPermissionsShowPrompt(origin: String, cb: GeolocationPermissions.Callback) { cb.invoke(origin, true, false) }
            override fun onCreateWindow(v: WebView, dialog: Boolean, user: Boolean, msg: Message): Boolean {
                // 新視窗（地圖導航等）→ 交給外部瀏覽器
                val tmp = WebView(this@WebPanelActivity)
                tmp.webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(w: WebView, r: WebResourceRequest): Boolean {
                        try { startActivity(Intent(Intent.ACTION_VIEW, r.url)) } catch (_: Exception) {}
                        return true
                    }
                }
                (msg.obj as WebView.WebViewTransport).webView = tmp; msg.sendToTarget(); return true
            }
        }
        if (panel == "me") {
            // 原生「顯示附近」開關：不受網站版本影響
            val dp = resources.displayMetrics.density
            val root = android.widget.LinearLayout(this).apply { orientation = android.widget.LinearLayout.VERTICAL; setBackgroundColor(0xFFFAF7F0.toInt()) }
            val bar = android.widget.LinearLayout(this).apply { orientation = android.widget.LinearLayout.HORIZONTAL; gravity = android.view.Gravity.CENTER_VERTICAL; setPadding((18 * dp).toInt(), (14 * dp).toInt(), (18 * dp).toInt(), (12 * dp).toInt()) }
            val txt = android.widget.LinearLayout(this).apply { orientation = android.widget.LinearLayout.VERTICAL }
            txt.addView(android.widget.TextView(this).apply { text = "顯示附近"; textSize = 17f; setTypeface(null, android.graphics.Typeface.BOLD); setTextColor(0xFF1A1A1A.toInt()) })
            txt.addView(android.widget.TextView(this).apply { text = "附近清單、側邊提示、店家與大樓（人與車一律顯示）"; textSize = 12f; setTextColor(0xFF666666.toInt()) })
            bar.addView(txt, android.widget.LinearLayout.LayoutParams(0, android.view.ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            nearSwitch = androidx.appcompat.widget.SwitchCompat(this).apply { isChecked = Config.showNearby; setOnCheckedChangeListener { _, on -> Config.showNearby = on } }
            bar.addView(nearSwitch)
            root.addView(bar)
            // 背景執行開關
            val bar2 = android.widget.LinearLayout(this).apply { orientation = android.widget.LinearLayout.HORIZONTAL; gravity = android.view.Gravity.CENTER_VERTICAL; setPadding((18 * dp).toInt(), (4 * dp).toInt(), (18 * dp).toInt(), (12 * dp).toInt()) }
            val txt2 = android.widget.LinearLayout(this).apply { orientation = android.widget.LinearLayout.VERTICAL }
            txt2.addView(android.widget.TextView(this).apply { text = "背景執行"; textSize = 17f; setTypeface(null, android.graphics.Typeface.BOLD); setTextColor(0xFF1A1A1A.toInt()) })
            txt2.addView(android.widget.TextView(this).apply { text = "螢幕關閉、手機放口袋或使用其他 App 時，仍讓附近的人準確辨識你（使用聲波測距與定位，較耗電）"; textSize = 12f; setTextColor(0xFF666666.toInt()) })
            bar2.addView(txt2, android.widget.LinearLayout.LayoutParams(0, android.view.ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            bar2.addView(androidx.appcompat.widget.SwitchCompat(this).apply { isChecked = Config.bgAllowed; setOnCheckedChangeListener { _, on -> Config.bgAllowed = on; if (!on) BgService.stop(this@WebPanelActivity) } })
            root.addView(bar2)
            root.addView(android.view.View(this).apply { setBackgroundColor(0xFFDDDDDD.toInt()) }, android.widget.LinearLayout.LayoutParams(-1, (1 * dp).toInt()))
            root.addView(web, android.widget.LinearLayout.LayoutParams(-1, 0, 1f))
            setContentView(root)
        } else setContentView(web)
        var frag = "p=$panel"
        Config.token?.let { if (panel != "auth") frag += "&t=$it" }
        intent.getStringExtra("pos")?.let { frag += "&pos=$it" }
        intent.getStringExtra("data")?.let { frag += "&d=" + URLEncoder.encode(it, "UTF-8").replace("+", "%20") }
        // v1.5.4：優先使用手機內的面板套件（不必等網路下載網頁），沒有才從伺服器載入
        val bundle = PanelBundle.html(this)
        if (bundle != null) {
            val boot = JSONObject().put("appv", Config.VERSION).put("native", "android").put("hash", frag)
            val i = bundle.indexOf("<head>")
            val doc = if (i >= 0) bundle.substring(0, i + 6) + "<script>window.GE_BOOT=$boot;</script>" + bundle.substring(i + 6) else bundle
            Perf.panelSource = "手機內建套件 ${PanelBundle.version(this)}"
            web.loadDataWithBaseURL(Config.server + "index.html", doc, "text/html", "utf-8", null)
        } else {
            Perf.panelSource = "伺服器（手機內套件下載中）"
            web.loadUrl(Config.server + "index.html?embed=1&native=android&appv=" + Config.VERSION + "&v=" + Config.VERSION + "#" + frag)
        }
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() { if (panel == "auth") finishAffinity() else finish() }
        })
    }

    override fun onDestroy() { web.destroy(); super.onDestroy() }
    override fun onStart() { super.onStart(); AppState.uiStart(this) }
    override fun onResume() { super.onResume(); Perf.panelOpened() }
    override fun onStop() { super.onStop(); AppState.uiStop(this) }

    inner class Bridge {
        @JavascriptInterface
        fun postMessage(json: String) {
            val m = try { JSONObject(json) } catch (e: Exception) { return }
            runOnUiThread {
                when (m.optString("type")) {
                    "ready" -> Perf.panelContent()
                    "close" -> finish()
                    "login" -> { m.optString("token").takeIf { it.isNotEmpty() }?.let { Config.token = it }; finish() }
                    "logout" -> { Config.token = null; Config.sosActive = false; SosService.stop(this@WebPanelActivity); finish() }
                    "sos" -> if (m.optBoolean("active")) SosService.start(this@WebPanelActivity) else SosService.stop(this@WebPanelActivity)
                    "show_nearby" -> { Config.showNearby = m.optBoolean("on"); nearSwitch?.isChecked = Config.showNearby }
                    "sos_details" -> m.optJSONObject("details")?.let { Config.sosDetails = it.toString() }
                }
            }
        }
    }
}
