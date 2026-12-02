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
        setContentView(web)
        var frag = "p=$panel"
        Config.token?.let { if (panel != "auth") frag += "&t=$it" }
        intent.getStringExtra("pos")?.let { frag += "&pos=$it" }
        intent.getStringExtra("data")?.let { frag += "&d=" + URLEncoder.encode(it, "UTF-8").replace("+", "%20") }
        web.loadUrl(Config.server + "index.html?embed=1&native=android#" + frag)
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() { if (panel == "auth") finishAffinity() else finish() }
        })
    }

    override fun onDestroy() { web.destroy(); super.onDestroy() }

    inner class Bridge {
        @JavascriptInterface
        fun postMessage(json: String) {
            val m = try { JSONObject(json) } catch (e: Exception) { return }
            runOnUiThread {
                when (m.optString("type")) {
                    "close" -> finish()
                    "login" -> { m.optString("token").takeIf { it.isNotEmpty() }?.let { Config.token = it }; finish() }
                    "logout" -> { Config.token = null; Config.sosActive = false; SosService.stop(this@WebPanelActivity); finish() }
                    "sos" -> if (m.optBoolean("active")) SosService.start(this@WebPanelActivity) else SosService.stop(this@WebPanelActivity)
                    "show_nearby" -> Config.showNearby = m.optBoolean("on")
                    "sos_details" -> m.optJSONObject("details")?.let { Config.sosDetails = it.toString() }
                }
            }
        }
    }
}
