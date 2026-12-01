# 黃金瞳 GoldenEyes — 原生 App（iOS ＋ Android）

打開 App、相機對準前方，畫面中的人、車、店家、大樓上方會出現訊息氣泡。

## 判定方式（依裝置能力自動選最準的）
| 等級 | 條件 | 方式 | 精度 |
|---|---|---|---|
| ① UWB 精準 | 雙方都是 iPhone 11 以上（U1/U2 晶片）| NearbyInteraction＋相機輔助，直接得到對方 3D 位置 | 約 10 cm、數度 |
| ① UWB 測向 | 雙方都是有 UWB 的 Android（Pixel Pro / Fold、Galaxy S+/Ultra 等）| Jetpack UWB 距離＋到達角 | 約 10 cm、±5–10° |
| ② 步態比對 | 其他所有手機 | 對方手機的走路加速度 vs 畫面中人物框的上下起伏 | 走動中數秒內鎖定 |
| ③ 近距推定 | 近處只有一位用戶且畫面中只有一個人 | 藍牙距離＋人物偵測 | 標示為「推定」|
| ④ GPS | 遠距離（> 10 m 且大於 GPS 誤差）| 方位角投影 | 遠處適用 |

近距離又無法判定方向時，會放到下方「附近」列，絕不把氣泡貼到錯的人頭上。

## 雲端編譯
push 後 GitHub Actions 自動編譯：
- Android：`Releases → android-latest → GoldenEyes.apk`
- iOS：`Releases → ios-latest → GoldenEyes-unsigned.ipa`（用 Sideloadly＋免費 Apple ID 安裝）
