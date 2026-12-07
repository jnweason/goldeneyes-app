/* 黃金瞳 GoldenEyes 測試版 0.9.0 — 手機 AR 前端
 * 相機（getUserMedia）＋ GPS（watchPosition）＋ 方向感測（DeviceOrientation）
 * 演算法與《系統架構設計書 v2.0》第 3、6 章一致。 */
(() => {
'use strict';
const VER = '1.5.10';
// v1.5.4：App 面板套件（panel.php）存在手機裡，由 App 以 window.GE_BOOT 傳入參數
const BOOT = window.GE_BOOT || null;
const QS = new URLSearchParams(location.search);
const APPV = BOOT ? BOOT.appv : QS.get('appv');
// 原生 App 嵌入模式：index.html?embed=1#t=權杖&p=面板&d=資料
const EMBED = BOOT ? true : QS.get('embed') === '1';
const HP = new URLSearchParams(BOOT ? (BOOT.hash || '') : location.hash.slice(1));
function postNative(msg) {
  try { if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ge) window.webkit.messageHandlers.ge.postMessage(msg); else if (window.GEAndroid) window.GEAndroid.postMessage(JSON.stringify(msg)); } catch {}
}
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const KC = { person: '#c9971c', vehicle: '#1fa3a3', merchant: '#e0654f', device: '#5b7cfa', building: '#8b5cf6', sos: '#e53935', floor: '#8b5cf6', house: '#8b5cf6' };
const D2R = Math.PI / 180, R2D = 180 / Math.PI;
const store = {
  get(k, d) { try { const v = localStorage.getItem('ge_' + k); return v === null ? d : JSON.parse(v); } catch { return d; } },
  set(k, v) { try { localStorage.setItem('ge_' + k, JSON.stringify(v)); } catch {} },
  del(k) { try { localStorage.removeItem('ge_' + k); } catch {} },
};


// ---------------- 狀態 ----------------
const S = {
  token: store.get('token', null), me: null, showNearby: store.get('showNearby', false),
  pos: null, acc: 999, speed: 0, lastFix: null,
  heading: null, pitch: 0, oriOK: false, manualYaw: 0,
  sim: false, front: false, zoom: 1, freeze: false, filter: 'all',
  entities: [], sync: null, syncing: false,
  calib: store.get('calib', { yaw: 0, fov: 66 }),
  detect: store.get('detect2', true),
  syncErr: null, lastSync: 0, syncOk: 0, startedAt: 0,
};

// ---------------- 小工具 ----------------
function toast(t, ms = 2600) { const el = $('#toast'); el.textContent = t; el.classList.add('show'); clearTimeout(toast.h); toast.h = setTimeout(() => el.classList.remove('show'), ms); }
const NET = { n: [], srv: [] };   // 伺服器回應時間（最近 20 次）
async function api(a, data = {}) {
  const t0 = performance.now();
  const r = await fetch('api/?a=' + encodeURIComponent(a), {
    method: 'POST', headers: { 'Content-Type': 'application/json', ...(S.token ? { 'X-Token': S.token } : {}) },
    body: JSON.stringify(data),
  });
  let j; try { j = await r.json(); } catch { throw new Error('伺服器回應異常（' + r.status + '）'); }
  NET.n.push(performance.now() - t0); if (j.srv_ms != null) NET.srv.push(j.srv_ms); if (NET.n.length > 20) NET.n.shift(); if (NET.srv.length > 20) NET.srv.shift();
  if (!j.ok) { if (r.status === 401 && a !== 'login') logoutLocal(); throw new Error(j.error || '發生錯誤'); }
  return j.data;
}
const ago = t => { const s = Math.max(0, Date.now() / 1000 - t); return s < 60 ? '剛剛' : s < 3600 ? Math.floor(s / 60) + ' 分鐘前' : s < 86400 ? Math.floor(s / 3600) + ' 小時前' : Math.floor(s / 86400) + ' 天前'; };
function haversine(a1, o1, a2, o2) { const p1 = a1 * D2R, p2 = a2 * D2R, dp = p2 - p1, dl = (o2 - o1) * D2R; const h = Math.sin(dp / 2) ** 2 + Math.cos(p1) * Math.cos(p2) * Math.sin(dl / 2) ** 2; return 2 * 6371008.8 * Math.asin(Math.min(1, Math.sqrt(h))); }
function bearing(a1, o1, a2, o2) { const p1 = a1 * D2R, p2 = a2 * D2R, dl = (o2 - o1) * D2R; return (Math.atan2(Math.sin(dl) * Math.cos(p2), Math.cos(p1) * Math.sin(p2) - Math.sin(p1) * Math.cos(p2) * Math.cos(dl)) * R2D + 360) % 360; }
const angDiff = (a, b) => ((a - b + 540) % 360) - 180;
function OneEuro(minCut = 1.0, beta = 0.02) { let x = null, dx = 0; return (v, dt) => { if (x === null || !isFinite(x)) { x = v; return v; } const a = c => 1 / (1 + 1 / (2 * Math.PI * c * dt)); dx += a(1) * ((v - x) / dt - dx); x += a(minCut + beta * Math.abs(dx)) * (v - x); return x; }; }

// ---------------- 演算法（設計書 3.3） ----------------
const effD = (d, z) => Math.max(d / Math.pow(z, 0.85), 0.5);
const scaleOf = de => Math.max(0.52, Math.min(1.45, Math.pow(10 / de, 0.62)));
const opacityOf = de => Math.max(0.72, Math.min(1, 1 - (de - 5) * 0.008));
function nextLod(d, p) { const H = .12; if (p == null) return d < 8 ? 1 : d <= 25 ? 2 : 3; if (p === 1) return d < 8 * (1 + H) ? 1 : d <= 25 * (1 + H) ? 2 : 3; if (p === 2) return d < 8 * (1 - H) ? 1 : d > 25 * (1 + H) ? 3 : 2; return d < 8 * (1 - H) ? 1 : d < 25 * (1 - H) ? 2 : 3; }

// ================= 登入 / 註冊 =================
function show(id) { for (const s of ['auth', 'start', 'ar']) $('#' + s).hidden = s !== id; }
$$('[data-auth]').forEach(b => b.onclick = () => { $$('[data-auth]').forEach(x => x.classList.toggle('on', x === b)); $('#fLogin').hidden = b.dataset.auth !== 'login'; $('#fReg').hidden = b.dataset.auth !== 'register'; $('#authErr').textContent = ''; });
async function authSubmit(ev, action) {
  ev.preventDefault(); const f = ev.target, btn = f.querySelector('button'); btn.disabled = true; $('#authErr').textContent = '';
  try { const d = await api(action, Object.fromEntries(new FormData(f))); S.token = d.token; S.me = d.me; store.set('token', d.token); if (EMBED) { postNative({ type: 'login', token: d.token, me: d.me }); return; } show('start'); }
  catch (e) { $('#authErr').textContent = e.message; } finally { btn.disabled = false; }
}
$('#fLogin').onsubmit = e => authSubmit(e, 'login');
$('#fReg').onsubmit = e => authSubmit(e, 'register');
function logoutLocal() { S.token = null; store.del('token'); stopAll(); if (EMBED) { postNative({ type: 'logout' }); return; } show('auth'); }

// ================= 感測器 =================
let camStream = null, geoWatch = null;
const vid = $('#vid');
async function startCamera() {
  if (camStream) camStream.getTracks().forEach(t => t.stop());
  camStream = null;
  if (S.sim || !navigator.mediaDevices?.getUserMedia) { $('#nocam').hidden = false; return false; }
  try {
    camStream = await navigator.mediaDevices.getUserMedia({ audio: false, video: { facingMode: { ideal: S.front ? 'user' : 'environment' }, width: { ideal: 1280 }, height: { ideal: 720 } } });
    vid.srcObject = camStream; await vid.play().catch(() => {});
    $('#nocam').hidden = true; return true;
  } catch (e) { $('#nocam').hidden = false; toast('無法開啟相機：' + (e.name === 'NotAllowedError' ? '請在瀏覽器設定允許相機' : e.message)); return false; }
}
function startGeo() {
  if (S.sim) { S.pos = { lat: 25.033964, lon: 121.564468 }; S.acc = 5; S.lastFix = Date.now(); return; }
  if (!navigator.geolocation) { toast('此瀏覽器不支援定位'); return; }
  geoWatch = navigator.geolocation.watchPosition(p => {
    const c = p.coords, prev = S.pos, pt = S.lastFix;
    S.pos = { lat: c.latitude, lon: c.longitude }; S.acc = c.accuracy || 50;
    S.alt = c.altitude != null ? c.altitude : null; S.altAcc = c.altitudeAccuracy != null ? c.altitudeAccuracy : null;
    store.set('lastpos', { lat: S.pos.lat, lon: S.pos.lon, acc: S.acc, alt: S.alt, t: Date.now() });
    if (c.speed != null && !isNaN(c.speed)) S.speed = c.speed;
    else if (prev && pt) { const dt = (p.timestamp - pt) / 1000; if (dt > 0.5) S.speed = haversine(prev.lat, prev.lon, S.pos.lat, S.pos.lon) / dt; }
    S.lastFix = p.timestamp;
  }, e => toast('定位失敗：' + (e.code === 1 ? '請允許位置權限' : e.message)), { enableHighAccuracy: true, maximumAge: 1000, timeout: 20000 });
}
const hFilt = { s: OneEuro(1.2, 0.03), c: OneEuro(1.2, 0.03) }, pFilt = OneEuro(1.5, 0.02);
let lastOri = 0;
function onOrientation(e) {
  if (e.alpha == null && e.webkitCompassHeading == null) return;
  const b = (e.beta || 0) * D2R, g = (e.gamma || 0) * D2R, a = (e.alpha || 0) * D2R;
  let h;
  if (typeof e.webkitCompassHeading === 'number' && !isNaN(e.webkitCompassHeading)) h = e.webkitCompassHeading; // iOS
  else if (e.absolute || e.type === 'deviceorientationabsolute') {
    // W3C DeviceOrientation 規格：由 alpha/beta/gamma 求後鏡頭朝向的羅盤方位
    const cA = Math.cos(a), sA = Math.sin(a), sB = Math.sin(b), cG = Math.cos(g), sG = Math.sin(g);
    const rA = -cA * sG - sA * sB * cG, rB = -sA * sG + cA * sB * cG;
    h = Math.atan(rA / rB); if (rB < 0) h += Math.PI; else if (rA < 0) h += 2 * Math.PI; h *= R2D;
  } else return;
  const scr = (screen.orientation && screen.orientation.angle) || window.orientation || 0;
  h = (h + scr + 360) % 360;
  const now = performance.now(), dt = Math.max(0.016, (now - lastOri) / 1000); lastOri = now;
  const sn = hFilt.s(Math.sin(h * D2R), dt), cs = hFilt.c(Math.cos(h * D2R), dt);
  S.heading = (Math.atan2(sn, cs) * R2D + 360) % 360;
  S.pitch = pFilt(Math.asin(Math.max(-1, Math.min(1, -Math.cos(b) * Math.cos(g)))) * R2D, dt); // 相機仰角：直立 = 0°
  S.oriOK = true;
}
async function startOrientation() {
  if (S.sim) return;
  try { if (typeof DeviceOrientationEvent !== 'undefined' && typeof DeviceOrientationEvent.requestPermission === 'function') { const r = await DeviceOrientationEvent.requestPermission(); if (r !== 'granted') toast('未允許方向感測，改用手動拖曳轉向'); } } catch {}
  if ('ondeviceorientationabsolute' in window) window.addEventListener('deviceorientationabsolute', onOrientation);
  else window.addEventListener('deviceorientation', onOrientation);
}
function stopAll() {
  if (camStream) camStream.getTracks().forEach(t => t.stop()); camStream = null;
  if (geoWatch != null) navigator.geolocation.clearWatch(geoWatch); geoWatch = null;
  clearInterval(syncTimer); syncTimer = null; running = false;
}
// 相機方向（含前鏡頭 180° 反轉、校正偏移、無感測時手動拖曳）
function camYaw() { const base = S.oriOK ? S.heading : S.manualYaw; return ((base + S.calib.yaw + (S.front ? 180 : 0)) % 360 + 360) % 360; }
function camPitch() { return S.oriOK ? (S.front ? -S.pitch : S.pitch) : 0; }

// ================= 啟動 =================
let running = false, syncTimer = null;
async function startAR(sim) {
  S.sim = sim; $('#startErr').textContent = '';
  try { await startOrientation(); } catch {}
  startGeo(); await startCamera();
  show('ar'); running = true; S.startedAt = Date.now(); resize();
  if (!syncTimer) syncTimer = setInterval(() => { if (!S.pushOn || Date.now() - (S.lastSync || 0) > 2800) doSync(); }, 1000);
  setTimeout(doSync, 600);
  startPush();
  if (S.detect) loadDetector();
  try { GESonic.unlock(); } catch {}
  if (S.sos && S.sos.active) setTimeout(startSOS, 800);
  if (!S.me) api('me').then(m => { S.me = m; updVis(); }).catch(() => {}); else updVis();
  requestAnimationFrame(frame);
  setTimeout(() => { if (!S.oriOK && !S.sim) toast('偵測不到方向感測器：請左右拖曳畫面來轉向', 4000); }, 3500);
}
$('#btnStart').onclick = () => startAR(false);
$('#btnStartSim').onclick = () => startAR(true);

// 即時推播（VPS 版）：有人移動時伺服器叫醒，立即同步；不支援時維持定時同步
let pushWs = null, pushBackoff = 1000;
async function startPush() {
  if (EMBED || pushWs || !S.token) return;
  let d = null; try { d = await api('ws_ticket'); } catch { return setTimeout(startPush, pushBackoff = Math.min(30000, pushBackoff * 2)); }
  if (!d) return;   // 共享主機沒有推播
  pushWs = new WebSocket(d.url + '?ticket=' + encodeURIComponent(d.ticket));
  pushWs.onopen = () => { S.pushOn = true; pushBackoff = 1000; };
  pushWs.onmessage = e => { try { if (JSON.parse(e.data).t === 'poke') { if (S.syncing) S.syncAgain = true; else doSync(); } } catch {} };
  pushWs.onclose = () => { S.pushOn = false; pushWs = null; if (running) setTimeout(startPush, pushBackoff = Math.min(30000, pushBackoff * 2)); };
}
async function doSync() {
  if (!running || !S.pos || S.syncing || !S.token) return;
  S.syncing = true;
  try {
    const d = await api('sync', { lat: S.pos.lat, lon: S.pos.lon, acc: Math.round(S.acc), speed: S.speed, heading: S.oriOK ? Math.round(S.heading) : null, alt: S.alt, alt_acc: S.altAcc });
    S.sync = d; S.entities = d.entities; S.syncErr = null; S.lastSync = Date.now(); S.syncOk++;
    afterSync(d);
    const n = d.unread + d.pending + (d.friend_req || 0); $('#badge').hidden = !n; $('#badge').textContent = n > 99 ? '99+' : n;
    let note = '';
    if (!d.visible) note = '你目前是隱身狀態：別人看不到你，依「互惠可見」你也看不到附近的人與車（店家仍會顯示）。點左上「雷達」開啟。';
    else if (d.zone) note = `你在屏蔽區「${d.zone}」內：位置不會公開，也不會被記錄。`;
    if (d.drive_lock) note = '車速超過 15 km/h：互動已鎖定，停車後即可傳訊。';
    $('#notice').hidden = !note; $('#notice').textContent = note;
  } catch (e) { S.syncErr = e.message; }
  finally { S.syncing = false; if (S.syncAgain) { S.syncAgain = false; doSync(); } }
}

// ================= 畫面與投影 =================
const cv = $('#cv'), ctx = cv.getContext('2d');
let VW = 0, VH = 0, DPR = 1;
function resize() { VW = innerWidth; VH = innerHeight; DPR = Math.min(2, devicePixelRatio || 1); cv.width = VW * DPR; cv.height = VH * DPR; }
addEventListener('resize', resize);
// 螢幕焦距（像素）：依影像實際比例做 aspect-fill，再乘數位變焦
function focalPx() {
  const vw = vid.videoWidth || VW, vh = vid.videoHeight || VH;
  const fLong = (Math.max(vw, vh) / 2) / Math.tan(S.calib.fov / 2 * D2R);
  const s = Math.max(VW / vw, VH / vh);
  return fLong * s * S.zoom;
}
function project(bear, elevDeg) {
  const f = focalPx(); const rel = angDiff(bear, camYaw());
  if (Math.abs(rel) >= 85) return { rel, off: true };
  let u = VW / 2 + f * Math.tan(rel * D2R);
  const v = VH / 2 - f * Math.tan((elevDeg - camPitch()) * D2R);
  if (S.front) u = VW - u;
  return { u, v, rel, off: u < -40 || u > VW + 40 };
}
function applyZoom() { vid.style.transform = `scale(${S.zoom})${S.front ? ' scaleX(-1)' : ''}`; $$('[data-z]').forEach(b => b.classList.toggle('on', +b.dataset.z === S.zoom)); }

// ---------- 裝置端人／車偵測（實驗功能，MediaPipe，Apache-2.0） ----------
let detector = null, dets = [], detBusy = false, lastDet = 0;
async function loadDetector() {
  if (detector) return;
  try {
    toast('正在載入人車偵測模組…');
    // 優先使用自己網站上的模組（不受 CDN 被擋影響），失敗再用 CDN
    const local = new URL('vendor/mediapipe/', location.href).href, V = 'https://cdn.jsdelivr.net/npm/@mediapipe/tasks-vision@0.10.14';
    let m, fs, model;
    try { m = await import(local + 'vision_bundle.mjs'); fs = await m.FilesetResolver.forVisionTasks(local + 'wasm'); model = local + 'efficientdet_lite0.tflite'; }
    catch { m = await import(V + '/vision_bundle.mjs'); fs = await m.FilesetResolver.forVisionTasks(V + '/wasm'); model = 'https://storage.googleapis.com/mediapipe-models/object_detector/efficientdet_lite0/int8/1/efficientdet_lite0.tflite'; }
    const mk = delegate => m.ObjectDetector.createFromOptions(fs, {
      baseOptions: { modelAssetPath: model, delegate },
      runningMode: 'VIDEO', scoreThreshold: 0.35, maxResults: 12,
      categoryAllowlist: ['person', 'car', 'truck', 'bus', 'motorcycle'],
    });
    try { detector = await mk('GPU'); } catch { detector = await mk('CPU'); }
    toast('人車偵測已啟用');
  } catch (e) { detector = null; S.detect = false; store.set('detect2', false); S.detErr = e.message; toast('偵測模組載入失敗，改用 GPS 浮動氣泡（' + e.message + '）', 5000); }
}
function runDetect(now) {
  if (!detector || detBusy || S.front || !camStream || vid.readyState < 2 || now - lastDet < 120) return;
  detBusy = true; lastDet = now;
  try {
    const r = detector.detectForVideo(vid, now);
    const vw = vid.videoWidth, vh = vid.videoHeight, s = Math.max(VW / vw, VH / vh) * S.zoom, f = focalPx();
    dets = (r.detections || []).map((d, i) => {
      const b = d.boundingBox, cat = d.categories[0].categoryName;
      const x0 = (b.originX - vw / 2) * s + VW / 2, x1 = (b.originX + b.width - vw / 2) * s + VW / 2;
      const y0 = (b.originY - vh / 2) * s + VH / 2, y1 = (b.originY + b.height - vh / 2) * s + VH / 2;
      const kind = cat === 'person' ? 'person' : 'vehicle';
      const hpx = Math.max(1, y1 - y0), depth = f * (kind === 'person' ? 1.68 : 1.5) / hpx; // 針孔先驗
      const bear = (camYaw() + Math.atan(((x0 + x1) / 2 - VW / 2) / f) * R2D + 360) % 360;
      return { i, kind, x0, x1, y0, y1, depth, ds: Math.max(0.3, depth * 0.12), bear };
    });
  } catch { dets = []; }
  detBusy = false;
}
// 綁定：以不確定度正規化的代價 → softmax（含「不在畫面」虛擬選項）→ 近 6 幀 5 幀投票
const votes = {};
function bindEntity(e, d, bear, claimed) {
  if (!detector || S.front || !dets.length) return null;
  const sigPos = Math.hypot(S.acc || 10, e.acc || 10);
  const sb = Math.max(3, Math.atan2(sigPos, Math.max(d, 1)) * R2D), sd = Math.max(1, sigPos);
  const cs = dets.filter(x => x.kind === e.kind && !claimed.has(x.i)).map(x => { const eb = angDiff(x.bear, bear) / sb, ed = (x.depth - d) / Math.hypot(x.ds, sd); return { x, c: eb * eb + ed * ed }; });
  if (!cs.length) return null;
  const ws = cs.map(o => Math.exp(-o.c / 2)), tot = ws.reduce((a, b) => a + b, 0) + Math.exp(-4.5);
  const bi = ws.indexOf(Math.max(...ws)), conf = ws[bi] / tot, best = cs[bi].x;
  const key = Math.round((best.x0 + best.x1) / 40); // 以畫面位置粗分作為簡易 track
  const v = votes[e.id] = (votes[e.id] || []).concat(conf >= 0.72 ? key : null).slice(-6);
  if (conf >= 0.72 && v.filter(k => k === key).length >= 5) { claimed.add(best.i); return { det: best, conf }; }
  return null;
}

// ---------- 每幀渲染 ----------
const els = {}, edgeEls = {}, filt = {}, lodOf = {};
let lastT = performance.now(), frozen = null;
function frame(now) {
  if (!running) return;
  const dt = Math.min(0.1, (now - lastT) / 1000) || 0.016; lastT = now;
  ctx.setTransform(DPR, 0, 0, DPR, 0, 0); ctx.clearRect(0, 0, VW, VH);
  if (!camStream) drawGrid();
  if (S.detect) runDetect(now);
  const st = [];
  st.push(S.pos ? `GPS ±${Math.round(S.acc)}m` : '等待 GPS…（位置尚未上傳，別人看不到你）');
  st.push(S.oriOK ? `方位 ${Math.round(camYaw())}°` : '手動轉向');
  if (S.front) st.push('前鏡頭羅盤模式');
  if (S.detect) st.push(detector ? `偵測 ${dets.length}` : '偵測載入中');
  const pl = S.sync && S.sync.place; if (pl) st.push(`${pl.name} ${pl.floor_label || '樓層未知'}${pl.src === 'code' ? '（掃碼）' : pl.src === 'gps' ? '（GPS 推估）' : pl.src === 'manual' ? '（手動）' : ''}`);
  if (S.syncErr) st.push('同步失敗：' + S.syncErr);
  else if (S.lastSync) { const n = S.entities.filter(e => e.kind !== 'merchant').length; const ago2 = Math.round((Date.now() - S.lastSync) / 1000); st.push(`附近 ${n} 人車` + (ago2 > 6 ? `（${ago2} 秒前）` : '')); }
  else if (S.pos) st.push('連線中…');
  if (S.pushOn) st.push('⚡即時');
  if (!S.showNearby) st.push('附近清單與店家已隱藏');
  $('#status').textContent = st.join(' · ');
  $('#status').classList.toggle('bad', !!S.syncErr || (!S.pos && Date.now() - S.startedAt > 8000));
  if (S.detect && detector) dets.forEach(d => { ctx.strokeStyle = d.kind === 'person' ? '#ffe08a99' : '#7fe0e099'; ctx.lineWidth = 1.2; ctx.strokeRect(d.x0, d.y0, d.x1 - d.x0, d.y1 - d.y0); });

  const codeAnch = scanCodes(now);
  const vis = [], edges = [], near = [], claimed = new Set();
  const ents = S.pos ? S.entities.map(e => ({ e, d: haversine(S.pos.lat, S.pos.lon, e.lat, e.lon), br: bearing(S.pos.lat, S.pos.lon, e.lat, e.lon) })).sort((a, b) => a.d - b.d) : [];
  for (const { e, d, br } of ents) {
    if (S.filter !== 'all' && S.filter !== e.kind) continue;
    if (!S.showNearby && (e.kind === 'merchant' || e.kind === 'building')) continue;   // 店家、大樓預設隱藏（我的 → 顯示附近）
    const ca = codeAnch.byEntity[e.id];  // 1. 定位碼（最準）
    const movable = e.kind === 'person' || e.kind === 'vehicle' || e.kind === 'device';
    const bound = !ca && movable ? bindEntity(e, d, br, claimed) : null; // 2. 影像偵測綁定
    let p, dist = d;
    if (ca) { p = { u: ca.u, v: ca.v, off: false }; }
    else if (bound) { p = { u: (bound.det.x0 + bound.det.x1) / 2, v: bound.det.y0 - 6, off: false }; dist = bound.det.depth; }
    else {
      // 3. GPS：距離小於雙方定位誤差時，方位角沒有意義 → 放到「就在附近」列，不亂指方向
      const nearR = Math.max(10, 0.8 * Math.hypot(S.acc || 10, e.acc || 10));
      if ((movable || e.kind === 'sos') && d < nearR) { near.push({ e, d }); continue; }
      if (e.kind === 'building' && d < (e.radius_m || 40) + Math.min(S.acc || 10, 30)) { near.push({ e, d, inside: true }); continue; } // 人在建築內：改列在下方
      const hgt = e.kind === 'merchant' ? 2.5 : e.kind === 'building' ? 8 : 0.8;
      p = project(br, Math.atan2(hgt, Math.max(d, 8)) * R2D);
    }
    if (p.off) { edges.push({ e, rel: p.rel, d }); continue; }
    const de = effD(dist, S.zoom); lodOf[e.id] = nextLod(de, lodOf[e.id]);
    const lod = lodOf[e.id], sc = scaleOf(de);
    vis.push({ e, u: p.u, v: p.v, ax: p.u, ay: p.v, d: dist, de, sc, op: opacityOf(de), lod, verified: !!ca, anchored: !!ca || !!bound || e.kind === 'merchant' || e.kind === 'building',
      w: (lod === 1 ? 250 : lod === 2 ? 160 : 44) * sc, h: (lod === 3 ? 44 : 54) * sc });
  }
  // 掃到定位碼、但不在附近名單中的對象（例如房屋碼、樓層碼、未公開車輛）
  for (const a of codeAnch.transient) {
    const e = codeEntity(a); const de = effD(a.estD, S.zoom); lodOf[e.id] = nextLod(Math.min(de, 7.9), lodOf[e.id]);
    vis.push({ e, u: a.u, v: a.v, ax: a.u, ay: a.v, d: a.estD, de, sc: 1, op: 1, lod: lodOf[e.id], verified: true, anchored: true, w: 250, h: 54 });
  }
  // 防重疊：近者優先，遠者往上推（3 次迭代）
  vis.sort((a, b) => a.d - b.d);
  for (let it = 0; it < 3; it++) for (let i = 1; i < vis.length; i++) for (let j = 0; j < i; j++) {
    const a = vis[j], b = vis[i];
    if (Math.min(a.u + a.w / 2, b.u + b.w / 2) - Math.max(a.u - a.w / 2, b.u - b.w / 2) > 0 && Math.min(a.v, b.v) - Math.max(a.v - a.h, b.v - b.h) > 0) b.v = a.v - a.h - 4;
  }
  const topLimit = 118; for (const b of vis) { if (b.v - b.h < topLimit) b.v = topLimit + b.h; b.u = Math.max(b.w / 2 + 6, Math.min(VW - 66 - b.w / 2, b.u)); } // 不蓋住頂部與右側按鈕
  const seen = new Set();
  for (const b of vis) {
    const e = b.e; seen.add(e.id);
    const F = filt[e.id] || (filt[e.id] = { u: OneEuro(), v: OneEuro(), s: OneEuro(1, 0) });
    if (S.freeze && frozen && frozen[e.id]) Object.assign(b, frozen[e.id]);
    else { b.u = F.u(b.u, dt); b.v = F.v(b.v, dt); b.sc = F.s(b.sc, dt); }
    if (Math.abs(b.v - b.ay) > 14 || Math.abs(b.u - b.ax) > 14) { ctx.strokeStyle = '#ffffffb0'; ctx.lineWidth = 1.2; ctx.beginPath(); ctx.moveTo(b.u, b.v); ctx.lineTo(b.ax, b.ay); ctx.stroke(); }
    renderBubble(b);
  }
  if (S.freeze && !frozen) { frozen = {}; vis.forEach(b => frozen[b.e.id] = { u: b.u, v: b.v, sc: b.sc }); }
  if (!S.freeze) frozen = null;
  for (const k in els) if (!seen.has(k)) els[k].style.display = 'none';
  renderEdges(S.showNearby ? edges : edges.filter(x => x.e.kind === 'sos'));
  renderNear(S.showNearby ? near : near.filter(x => x.e.kind === 'sos'));
  requestAnimationFrame(frame);
}
function drawGrid() {
  ctx.strokeStyle = '#ffffff22'; ctx.lineWidth = 1; ctx.fillStyle = '#ffffff70'; ctx.font = '12px sans-serif'; ctx.textAlign = 'center';
  const lbl = { 0: '北', 90: '東', 180: '南', 270: '西' };
  for (let a = 0; a < 360; a += 15) { const p = project(a, 0); if (p.off) continue; ctx.beginPath(); ctx.moveTo(p.u, p.v - 8); ctx.lineTo(p.u, p.v + 8); ctx.stroke(); if (a % 45 === 0) ctx.fillText(lbl[a] || a + '°', p.u, p.v + 24); }
  const h = project(camYaw(), 0); ctx.beginPath(); ctx.moveTo(0, h.v); ctx.lineTo(VW, h.v); ctx.stroke(); ctx.textAlign = 'left';
}
function initial(e) { return esc([...(e.name || '?')][0]); }
function renderBubble(b) {
  const e = b.e; let el = els[e.id];
  if (!el) { el = document.createElement('div'); el.className = 'bub'; el.style.setProperty('--k', KC[e.kind] || '#c9971c'); el.onclick = () => (e.codeInfo ? openCodeInfo(e.codeInfo) : openEntity(e.id)); $('#bubbles').appendChild(el); els[e.id] = el; }
  const dTxt = b.anchored ? Math.round(b.d) + 'm' : Math.round(b.d) + 'm';
  const sub = e.kind === 'merchant' ? (e.rating ? `★${e.rating} (${e.reviews})` : '尚無評論') + (e.floor_label ? ' · ' + e.floor_label : '')
    : e.kind === 'building' ? `${e.people || 0} 人在內${e.sos ? ' · ⚠ ' + e.sos + ' 求救' : ''}`
    : e.kind === 'sos' ? (e.stale ? `最後訊號 ${Math.round((e.age || 0) / 60)} 分鐘前` : '求救中') : (e.floor_label ? e.floor_label + floorDiff(e) : '');
  const msg = e.kind === 'merchant' ? (e.text || sub) : e.kind === 'building' || e.kind === 'sos' ? sub : (e.text || sub);
  const dc = e.kind === 'sos' ? 'sos' : e.friend ? 'fr' : '';
  const key = [b.lod, dc, e.name, msg].join('|');
  if (el.dataset.k !== key) {
    el.dataset.k = key; el.className = 'bub l' + b.lod;
    el.innerHTML = `<div class="lab"><span class="gdot ${dc}"></span><span class="nm">${esc(e.name.slice(0, 16))}</span></div>` + (msg ? `<div class="gmsg">&lt;${esc(msg.slice(0, 28))}&gt;</div>` : '');
    el.setAttribute('aria-label', e.name + ' ' + dTxt);
  }
  el.style.display = ''; el.style.opacity = b.op; el.style.zIndex = Math.round(10000 - b.d);
  el.style.transform = `translate(${b.u.toFixed(1)}px,${b.v.toFixed(1)}px) translate(-50%,-100%) scale(${Math.max(0.82, Math.min(1.2, b.sc)).toFixed(3)})`;
}
function renderEdges(list) {
  const seen = new Set();
  const left = list.filter(x => (S.front ? -x.rel : x.rel) < 0).sort((a, b) => a.d - b.d).slice(0, 4);
  const right = list.filter(x => (S.front ? -x.rel : x.rel) >= 0).sort((a, b) => a.d - b.d).slice(0, 4);
  [[left, 'l'], [right, 'r']].forEach(([arr, side]) => arr.forEach((x, i) => {
    const e = x.e; seen.add(e.id); let el = edgeEls[e.id];
    if (!el) { el = document.createElement('div'); el.className = 'edge'; el.onclick = () => openEntity(e.id); $('#edges').appendChild(el); edgeEls[e.id] = el; }
    el.style.setProperty('--k', KC[e.kind] || '#c9971c');
    el.textContent = (side === 'l' ? '‹ ' : '') + e.name.slice(0, 8) + ' ' + Math.round(x.d) + 'm' + (side === 'r' ? ' ›' : '');
    el.style.display = ''; el.style.top = (VH * 0.64 + i * 40) + 'px';
    el.style.left = side === 'l' ? '8px' : ''; el.style.right = side === 'r' ? '68px' : '';
  }));
  for (const k in edgeEls) if (!seen.has(k)) edgeEls[k].style.display = 'none';
}

let nearKey = '';
function renderNear(list) {
  const box = $('#near');
  const key = list.map(x => x.e.id + ':' + Math.round(x.d)).join(',') + '|' + !!detector;
  if (key === nearKey) return; nearKey = key;
  if (!list.length) { box.hidden = true; box.innerHTML = ''; return; }
  box.hidden = false;
  box.innerHTML = `<div class="nh">就在你附近 <span>（距離小於 GPS 誤差，無法判斷方向；請對方開啟「信標模式」，鏡頭對準即可精準辨識）</span></div>` +
    list.map(x => `<button class="nc" data-id="${esc(x.e.id)}" style="--k:${KC[x.e.kind] || '#c9971c'}"><i>${initial(x.e)}</i>${esc(x.e.name.slice(0, 10))}<small>${x.inside ? '你在建築內 · 看樓層' : x.e.kind === 'sos' ? '求救！約 ' + Math.max(1, Math.round(x.d)) + 'm' : '約 ' + Math.max(1, Math.round(x.d)) + 'm'}</small></button>`).join('');
  $$('.nc', box).forEach(b => b.onclick = () => openEntity(b.dataset.id));
}

// ---------------- 手勢：拖曳轉向（無方向感測時）、雙指縮放 ----------------
const ptrs = new Map(); let pinch0 = null;
const arEl = $('#ar');
arEl.addEventListener('pointerdown', ev => { if (ev.target.closest('.sheet,.hud,.side,.nav,.bub,.edge,#near')) return; ptrs.set(ev.pointerId, { x: ev.clientX, y: ev.clientY }); if (ptrs.size === 2) { const [a, b] = [...ptrs.values()]; pinch0 = { d: Math.hypot(a.x - b.x, a.y - b.y), z: S.zoom }; } });
arEl.addEventListener('pointermove', ev => {
  const p = ptrs.get(ev.pointerId); if (!p) return;
  if (ptrs.size === 2 && pinch0) { p.x = ev.clientX; p.y = ev.clientY; const [a, b] = [...ptrs.values()]; setZoom(pinch0.z * Math.hypot(a.x - b.x, a.y - b.y) / pinch0.d, true); return; }
  const dx = ev.clientX - p.x; p.x = ev.clientX; p.y = ev.clientY;
  if (!S.oriOK) S.manualYaw = (S.manualYaw - dx * 0.15 / S.zoom * (S.front ? -1 : 1) + 360) % 360;
});
const ptrUp = ev => { ptrs.delete(ev.pointerId); if (ptrs.size < 2) pinch0 = null; };
arEl.addEventListener('pointerup', ptrUp); arEl.addEventListener('pointercancel', ptrUp);
arEl.addEventListener('wheel', ev => { if (ev.target.closest('.sheet')) return; ev.preventDefault(); setZoom(S.zoom * Math.exp(-ev.deltaY * 0.0015), true); }, { passive: false });
function setZoom(z, free) { S.zoom = Math.max(1, Math.min(4, free ? z : z)); if (!free) S.zoom = z; applyZoom(); }
$$('[data-z]').forEach(b => b.onclick = () => setZoom(+b.dataset.z));
$('#bFlip').onclick = async () => { S.front = !S.front; $('#bFlip').textContent = S.front ? '前鏡' : '後鏡'; $('#bFlip').classList.toggle('on', S.front); S.zoom = 1; await startCamera(); applyZoom(); toast(S.front ? '前鏡頭羅盤模式：氣泡以方向顯示，不錨定到特定人' : '後鏡頭模式'); };
$('#bFreeze').onclick = () => { S.freeze = !S.freeze; $('#bFreeze').classList.toggle('on', S.freeze); toast(S.freeze ? '已凍結氣泡位置，方便點擊' : '已解除凍結'); };
$$('[data-f]').forEach(b => b.onclick = () => { S.filter = b.dataset.f; $$('[data-f]').forEach(x => x.classList.toggle('on', x === b)); });
function updVis() { const v = S.me && S.me.is_visible; $('#pVis').textContent = v ? '雷達：探索中' : '雷達：已隱身'; $('#pVis').className = 'pill ' + (v ? 'on' : 'off'); }
$('#pVis').onclick = async () => { try { S.me = await api('update_profile', { is_visible: S.me && S.me.is_visible ? 0 : 1 }); updVis(); toast(S.me.is_visible ? '已公開：附近開啟雷達的人可以看到你' : '已隱身：位置已從伺服器移除'); doSync(); } catch (e) { toast(e.message); } };

// ================= 底部抽屜 =================
const sheet = $('#sheet'), body = $('#sheetBody');
let sheetCtx = null, chatPoll = null;
function openSheet(html, ctxName) { body.innerHTML = html; sheet.classList.add('open'); sheetCtx = ctxName; body.scrollTop = 0; const x = $('.x', body); if (x) x.onclick = closeSheet; }
function closeSheet() { sheet.classList.remove('open'); sheetCtx = null; clearInterval(chatPoll); chatPoll = null; setNav('radar'); try { GESonic.stopListen(); } catch {} if (EMBED && !(S.sos && S.sos.active && !$('#sosov').hidden)) postNative({ type: 'close' }); }
function setNav(n) { $$('[data-nav]').forEach(b => b.classList.toggle('on', b.dataset.nav === n)); }
$$('[data-nav]').forEach(b => b.onclick = () => { setNav(b.dataset.nav); clearInterval(chatPoll); chatPoll = null; ({ radar: closeSheet, chats: openChats, shops: openShops, me: openMe, rescue: openRescue })[b.dataset.nav](); });
const head = (title, avatar) => `<div class="sh-h">${avatar || ''}<h3>${esc(title)}</h3><button class="x" aria-label="關閉">×</button></div>`;

// ---------- 人物 / 車輛卡片 ----------
function openEntity(id) {
  const e = S.entities.find(x => x.id === id); if (!e) return;
  if (e.kind === 'merchant') return openMerchant(e.ref);
  if (e.kind === 'building') return openBuilding(e.ref);
  if (e.kind === 'sos') return openSosDetail(e.ref);
  openPerson(e);
}
async function openPerson(e) {
  const d = S.pos ? Math.round(haversine(S.pos.lat, S.pos.lon, e.lat, e.lon)) : '?';
  const av = `<div class="av-l" style="background:${KC[e.kind]}">${initial(e)}</div>`;
  openSheet(head(e.name, av) + `<p class="sub">${e.kind === 'vehicle' ? '車友' : '實境交友'}${e.club ? '・' + esc(e.club) : ''} · 約 ${d}m（定位誤差 ±${Math.round(e.acc)}m）${e.is_bot ? ' · 示範假人' : ''}</p><div class="card">${esc(e.text)}</div><div id="pc">載入中…</div>`, 'person');
  try {
    const c = await api('user_card', { id: e.ref });
    const conv = c.conversation, lock = S.sync && S.sync.drive_lock;
    let h = '';
    if (lock) h += '<div class="lock">車速超過 15 km/h，行進中無法傳訊。</div>';
    else if (!conv) {
      h += `<p class="small">${c.allow_dm ? '對方開放直接私訊。' : '對方需要先同意你的招呼，才能開始聊天。'}每天最多主動打招呼 20 次。</p>
        <div class="chips">${['嗨！看到你的氣泡了', '我也在附近', '一起喝杯咖啡嗎？', '同款車友你好！'].map(t => `<button data-q="${esc(t)}">${esc(t)}</button>`).join('')}</div>
        <div class="send"><input class="in" id="ib" maxlength="300" placeholder="或輸入自己的招呼…"><button class="btn p" id="ibs">送出</button></div>`;
    } else if (conv.status === 'accepted') h += `<button class="btn p wide" id="goChat">開啟對話</button>`;
    else if (conv.status === 'pending' && conv.mine) h += '<div class="card">已送出招呼，等待對方同意。</div>';
    else if (conv.status === 'pending') h += `<div class="card">對方向你打了招呼</div><div class="row"><button class="btn p" data-r="1">接受</button><button class="btn" data-r="0">婉拒</button></div>`;
    else h += '<div class="card">這段對話已關閉。</div>';
    const fs = c.friend || 'none';
    h += `<div class="card fr-card">${fs === 'friend' ? '<b><span class="fdot fr"></span>你們是好友</b><button class="btn" id="frx">刪除好友</button>'
      : fs === 'sent' ? '<b>已送出好友邀請，等待對方確認</b><button class="btn" id="frx">取消邀請</button>'
      : fs === 'received' ? '<b>對方想加你為好友</b><div class="row"><button class="btn p" id="fra">接受</button><button class="btn" id="frd">婉拒</button></div>'
      : '<button class="btn p wide" id="frq">＋ 加為好友</button><span class="small">成為好友後，對方的名稱前會顯示閃爍的黃色圓點</span>'}</div>`;
    h += `<div class="row"><button class="btn d" id="blk">封鎖</button><button class="btn" id="rep">檢舉</button></div>`;
    $('#pc').innerHTML = h;
    const fset = v => { const x = S.entities.find(y => y.id === e.id); if (x) x.friend = v === 'friend' ? 1 : 0; postNative({ type: 'friend', id: e.ref, state: v }); };
    const fdo = (a, p, msg) => async () => { try { const r = await api(a, { id: e.ref, ...p }); fset(r.friend); toast(msg); openPerson(e); } catch (er) { toast(er.message); } };
    if ($('#frq')) $('#frq').onclick = fdo('friend_request', {}, '已送出好友邀請');
    if ($('#fra')) $('#fra').onclick = fdo('friend_respond', { accept: 1 }, '你們已成為好友');
    if ($('#frd')) $('#frd').onclick = fdo('friend_respond', { accept: 0 }, '已婉拒');
    if ($('#frx')) $('#frx').onclick = () => confirmBox(fs === 'friend' ? `確定刪除好友 ${e.name}？` : '確定取消好友邀請？', fdo('friend_remove', {}, fs === 'friend' ? '已刪除好友' : '已取消邀請'));
    const send = async t => { if (!t) return; try { const cv = await api('start_chat', { to: e.ref, body: t }); toast(cv.status === 'accepted' ? '已送出' : '已送入對方的招呼匣'); if (cv.status === 'accepted') openThread(cv.id, e.name); else openPerson(e); } catch (er) { toast(er.message); } };
    $$('[data-q]', body).forEach(b => b.onclick = () => send(b.dataset.q));
    if ($('#ibs')) { $('#ibs').onclick = () => send($('#ib').value.trim()); $('#ib').onkeydown = ev => { if (ev.key === 'Enter') send(ev.target.value.trim()); }; }
    if ($('#goChat')) $('#goChat').onclick = () => openThread(conv.id, e.name);
    $$('[data-r]', body).forEach(b => b.onclick = async () => { try { await api('respond_chat', { id: conv.id, accept: b.dataset.r === '1' }); b.dataset.r === '1' ? openThread(conv.id, e.name) : openPerson(e); } catch (er) { toast(er.message); } });
    $('#blk').onclick = () => confirmBox(`確定封鎖 ${e.name}？封鎖後雙方互相看不到氣泡，也無法傳訊。`, async () => { await api('block', { id: e.ref }); toast('已封鎖'); S.entities = S.entities.filter(x => x.id !== e.id); closeSheet(); });
    $('#rep').onclick = () => reportBox('user', e.ref);
  } catch (er) { $('#pc').textContent = er.message; }
}
function confirmBox(text, fn) {
  const box = document.createElement('div'); box.className = 'card';
  box.innerHTML = `<p style="margin:0 0 8px">${esc(text)}</p><div class="row"><button class="btn d">確定</button><button class="btn">取消</button></div>`;
  body.appendChild(box); box.scrollIntoView({ block: 'end' });
  const [ok, no] = $$('button', box); ok.onclick = async () => { try { await fn(); } catch (e) { toast(e.message); } box.remove(); }; no.onclick = () => box.remove();
}
function reportBox(type, id) {
  const box = document.createElement('div'); box.className = 'card';
  box.innerHTML = `<b>檢舉原因</b><select class="in"><option value="harassment">騷擾</option><option value="stalking">跟蹤</option><option value="spam">廣告 / 詐騙</option><option value="fake">假帳號</option><option value="minor">疑似未成年</option><option value="other">其他</option></select><input class="in" maxlength="200" placeholder="補充說明（選填）"><div class="row"><button class="btn p">送出檢舉</button><button class="btn">取消</button></div>`;
  body.appendChild(box); box.scrollIntoView({ block: 'end' });
  const [ok, no] = $$('button', box);
  ok.onclick = async () => { try { await api('report', { target_type: type, target_id: id, reason: $('select', box).value, detail: $('input', box).value }); toast('已收到檢舉，我們會盡快處理'); box.remove(); } catch (e) { toast(e.message); } };
  no.onclick = () => box.remove();
}

// ---------- 訊息 ----------
async function openChats() {
  openSheet(head('訊息') + '<div id="cl">載入中…</div>', 'chats');
  try {
    const list = await api('conversations');
    const pend = list.filter(c => c.status === 'pending' && !c.mine), rest = list.filter(c => !(c.status === 'pending' && !c.mine));
    let h = '';
    if (pend.length) h += '<p class="small"><b>招呼匣</b>（對方等你同意）</p>' + pend.map(c => `<div class="card"><b>${esc(c.other_name)}</b><div class="small">${esc(c.last)}</div><div class="row"><button class="btn p" data-acc="${c.id}">接受</button><button class="btn" data-dec="${c.id}">婉拒</button></div></div>`).join('');
    h += rest.length ? rest.map(c => `<div class="li" data-open="${c.id}" data-name="${esc(c.other_name)}"><div class="av-l" style="width:42px;height:42px;font-size:17px;background:var(--gold)">${esc([...c.other_name][0])}</div><div class="t"><b>${esc(c.other_name)}</b><span>${c.status === 'pending' ? '等待對方同意…' : c.status === 'declined' ? '對方婉拒了' : esc(c.last)}</span></div>${c.unread ? `<span class="cnt">${c.unread}</span>` : `<span class="small">${ago(c.last_at)}</span>`}</div>`).join('')
      : (pend.length ? '' : '<p class="sub">還沒有對話。回到雷達，點附近的氣泡打聲招呼吧！</p>');
    $('#cl').innerHTML = h;
    $$('[data-open]', body).forEach(el => el.onclick = () => openThread(+el.dataset.open, el.dataset.name));
    $$('[data-acc],[data-dec]', body).forEach(b => b.onclick = async () => { try { const acc = !!b.dataset.acc; await api('respond_chat', { id: +(b.dataset.acc || b.dataset.dec), accept: acc }); toast(acc ? '已接受，可以開始聊天' : '已婉拒'); openChats(); doSync(); } catch (e) { toast(e.message); } });
  } catch (e) { $('#cl').textContent = e.message; }
}
async function openThread(id, name) {
  setNav('chats');
  openSheet(`<div class="sh-h"><button class="back" aria-label="返回">‹</button><h3>${esc(name)}</h3><button class="x" aria-label="關閉">×</button></div><div class="msgs" id="ms"></div><div class="send"><input class="in" id="mi" maxlength="1000" placeholder="輸入訊息…"><button class="btn p" id="msd">傳送</button></div>`, 'thread');
  $('.back', body).onclick = openChats;
  let last = 0;
  const load = async () => {
    try {
      const r = await api('messages', { id, after: last });
      const ms = $('#ms'); if (!ms) return;
      if (r.conversation.status === 'pending' && !ms.dataset.p) { ms.dataset.p = 1; ms.insertAdjacentHTML('beforeend', '<div class="sys">等待對方同意你的招呼</div>'); }
      r.messages.forEach(m => { last = Math.max(last, m.id); ms.insertAdjacentHTML('beforeend', `<div class="msg ${m.me ? 'me' : ''}">${esc(m.body)}</div>`); });
      if (r.messages.length) body.scrollTop = body.scrollHeight;
    } catch (e) { toast(e.message); }
  };
  const send = async () => { const t = $('#mi').value.trim(); if (!t) return; try { await api('send', { id, body: t }); $('#mi').value = ''; load(); } catch (e) { toast(e.message); } };
  $('#msd').onclick = send; $('#mi').onkeydown = ev => { if (ev.key === 'Enter') send(); };
  await load(); clearInterval(chatPoll); chatPoll = setInterval(load, 3000);
}

// ---------- 店家 ----------
let star = 5;
async function openMerchant(id, sort = 'new') {
  setNav('shops');
  openSheet(head('店家') + '<div id="mc">載入中…</div>', 'merchant');
  try {
    const m = await api('merchant', { id, sort });
    $('.sh-h h3', body).textContent = m.name;
    const d = S.pos ? Math.round(haversine(S.pos.lat, S.pos.lon, m.lat, m.lon)) : null;
    const max = Math.max(1, ...Object.values(m.dist));
    let h = `<p class="sub">${esc(m.category)}${m.is_test ? '・測試店家' : ''} · ${d != null ? '距離約 ' + d + 'm' : ''}</p>`;
    h += `<div class="card"><div style="font-size:28px;font-weight:900">${m.rating ? '★ ' + m.rating : '尚無評分'} <span class="small">${m.count} 則評論</span></div>${[5, 4, 3, 2, 1].map(s => `<div class="bar"><span>${s}★</span><i style="width:${(m.dist[s] || 0) / max * 100}%"></i><span>${m.dist[s] || 0}</span></div>`).join('')}<p class="small" style="margin:6px 0 0">${esc(m.intro)}</p></div>`;
    h += `<div class="card"><b>寫評論</b><div class="stars" role="radiogroup" aria-label="評分">${[1, 2, 3, 4, 5].map(i => `<button data-s="${i}" class="${i <= star ? 'on' : ''}" aria-label="${i} 星">★</button>`).join('')}</div>
      <textarea class="in" id="rvt" rows="3" maxlength="500" placeholder="分享你的體驗…"></textarea><button class="btn p wide" id="rvs">送出評論</button>
      <p class="small">${d != null && d <= m.radius_m + 30 ? '你在店家範圍附近，評論會標記「現場認證」。' : '距離店家較遠，評論不會有「現場認證」徽章。'}30 天內每家店限評一次。</p></div>`;
    h += `<div class="row"><span class="small">排序</span>${[['new', '最新'], ['top', '最高分'], ['onsite', '現場認證']].map(([k, t]) => `<button class="btn ${k === sort ? 'p' : ''}" data-sort="${k}">${t}</button>`).join('')}</div>`;
    h += m.reviews.map(r => `<div class="rv"><b>${'★'.repeat(r.rating)}</b>${r.onsite ? '<span class="badge">現場認證</span>' : ''}<div>${esc(r.content)}</div><div class="meta">${esc(r.nickname)} · ${ago(r.at)}${r.mine ? '' : ` · <a href="#" data-rr="${r.id}">檢舉</a>`}</div></div>`).join('') || '<p class="sub">還沒有評論，成為第一個吧！</p>';
    if (m.mine) h = `<div class="card own"><b>我的店家管理</b>
      <label>店名<input id="en" maxlength="40" value="${esc(m.name)}"></label>
      <label>類別<input id="ec" maxlength="20" value="${esc(m.category)}"></label>
      <label>一句話亮點（氣泡顯示）<input id="ei" maxlength="40" value="${esc(m.intro)}"></label>
      <label>現場認證範圍<select id="er">${[15, 30, 40, 60, 80, 120, 200, 300].map(r => `<option value="${r}" ${r === m.radius_m ? 'selected' : ''}>${r} 公尺</option>`).join('')}</select></label>
      <div class="sw"><span><b>把店家位置移到我目前的位置</b><br><span class="small">搬遷或當初建錯位置時使用</span></span><input type="checkbox" id="emv"></div>
      <div class="row"><button class="btn p" id="esv">儲存修改</button><button class="btn d" id="edl">刪除店家</button></div></div>` + h;
    $('#mc').innerHTML = h;
    if (m.mine) {
      $('#esv').onclick = async () => {
        const p = { id, name: $('#en').value.trim(), category: $('#ec').value.trim(), intro: $('#ei').value.trim(), radius_m: +$('#er').value };
        if ($('#emv').checked) { if (!S.pos) return toast('還沒有取得 GPS 位置'); Object.assign(p, { move_here: 1, lat: S.pos.lat, lon: S.pos.lon }); }
        try { await api('merchant_update', p); toast('已儲存，雷達幾秒內更新'); postNative({ type: 'refresh' }); doSync(); openMerchant(id, sort); } catch (e) { toast(e.message); }
      };
      $('#edl').onclick = () => confirmBox(`確定刪除「${m.name}」？店家與所有評論都會永久刪除，無法復原。`, async () => { await api('merchant_delete', { id }); toast('店家已刪除'); S.entities = S.entities.filter(x => x.id !== 'm' + id); postNative({ type: 'refresh' }); doSync(); openShops(); });
    }
    $$('[data-s]', body).forEach(b => b.onclick = () => { star = +b.dataset.s; $$('[data-s]', body).forEach(x => x.classList.toggle('on', +x.dataset.s <= star)); });
    $$('[data-sort]', body).forEach(b => b.onclick = () => openMerchant(id, b.dataset.sort));
    $$('[data-rr]', body).forEach(a => a.onclick = ev => { ev.preventDefault(); reportBox('review', +a.dataset.rr); });
    $('#rvs').onclick = async () => {
      const t = $('#rvt').value.trim(); if (!t) return toast('請先寫一點內容');
      try { const r = await api('review_add', { merchant_id: id, rating: star, content: t, ...(S.pos ? { lat: S.pos.lat, lon: S.pos.lon, acc: Math.round(S.acc) } : {}) }); toast(r.onsite ? '評論已送出（現場認證）' : '評論已送出'); openMerchant(id, sort); doSync(); } catch (e) { toast(e.message); }
    };
  } catch (e) { $('#mc').textContent = e.message; }
}
function openShops() {
  const list = S.entities.filter(e => e.kind === 'merchant').map(e => ({ e, d: S.pos ? haversine(S.pos.lat, S.pos.lon, e.lat, e.lon) : e.dist })).sort((a, b) => a.d - b.d);
  let h = head('附近店家');
  h += list.length ? list.map(({ e, d }) => `<div class="li" data-m="${e.ref}"><div class="av-l" style="width:42px;height:42px;font-size:17px;background:var(--mer)">${initial(e)}</div><div class="t"><b>${esc(e.name)}</b><span>${e.rating ? '★' + e.rating + '（' + e.reviews + '）· ' : ''}${esc(e.text)}</span></div><span class="small">${Math.round(d)}m</span></div>`).join('')
    : '<p class="sub">2 公里內還沒有店家。你可以在下方建立一家測試店家。</p>';
  h += '<div id="mym"></div>';
  h += `<div class="card"><b>在目前位置建立測試店家</b><p class="small">正式版需經營業登記與地點認證；測試版任何帳號都可建立，方便測試評論功能。</p>
    <label>店名<input id="mn" maxlength="40" placeholder="例如：晨光手沖咖啡"></label>
    <label>類別<input id="mcat" maxlength="20" placeholder="咖啡、餐廳、書店…"></label>
    <label>一句話亮點（氣泡顯示）<input id="mi2" maxlength="40" placeholder="手沖單品買一送一"></label>
    <label>現場認證範圍<select id="mr"><option value="30">30 公尺</option><option value="40" selected>40 公尺</option><option value="80">80 公尺</option></select></label>
    <button class="btn p wide" id="mcs">建立在我目前的位置</button></div>`;
  openSheet(h, 'shops');
  $$('[data-m]', body).forEach(el => el.onclick = () => openMerchant(+el.dataset.m));
  api('my_merchants').then(ms => {
    if (!ms.length || !$('#mym')) return;
    $('#mym').innerHTML = '<div class="card"><b>我建立的店家（點選可修改或刪除）</b>' + ms.map(x => `<div class="li" data-mm="${x.id}"><div class="t"><b>${esc(x.name)}</b><span>${esc(x.category)}${x.intro ? ' · ' + esc(x.intro) : ''}</span></div><span class="btn" style="min-height:34px;padding:4px 12px">管理</span></div>`).join('') + '</div>';
    $$('[data-mm]', body).forEach(el => el.onclick = () => openMerchant(+el.dataset.mm));
  }).catch(() => {});
  $('#mcs').onclick = async () => {
    if (!S.pos) return toast('還沒有取得 GPS 位置');
    const name = $('#mn').value.trim(); if (!name) return toast('請輸入店名');
    try { await api('merchant_create', { name, category: $('#mcat').value.trim(), intro: $('#mi2').value.trim(), lat: S.pos.lat, lon: S.pos.lon, radius_m: +$('#mr').value }); toast('已建立，幾秒後會出現在雷達上'); await doSync(); openShops(); } catch (e) { toast(e.message); }
  };
}

// ---------- 我的 / 設定 ----------
async function openMe() {
  // 有快取資料就立即顯示，背景再更新（避免每次點「我的」都要等伺服器）
  if (!S.me) { try { S.me = await api('me'); } catch (e) { return toast(e.message); } }
  else api('me').then(m => { S.me = m; }).catch(() => {});
  const m = S.me;
  let h = head('我的');
  // App 版的「顯示附近」開關由原生介面提供（面板頂端）
  if (!EMBED) h += `<div class="card"><div class="sw"><span><b>顯示附近</b><br><span class="small">顯示下方「就在你附近」清單、側邊方向提示、店家與大樓名稱（預設隱藏）。鏡頭中的人與車、求救訊號一律顯示</span></span><input type="checkbox" id="shn" ${S.showNearby ? 'checked' : ''}></div></div>`;
  h += `<div class="card"><div class="sw"><span><b>雷達公開</b><br><span class="small">關閉時別人看不到你，你也看不到人與車</span></span><input type="checkbox" id="sv" ${m.is_visible ? 'checked' : ''}></div>
    <div class="sw"><span><b>允許直接私訊</b><br><span class="small">關閉時，陌生人需先經你同意</span></span><input type="checkbox" id="sd" ${m.allow_dm ? 'checked' : ''}></div></div>
    <div class="card"><b>我的氣泡</b>
    <label>暱稱<input id="nk" maxlength="20" value="${esc(m.nickname)}"></label>
    <label>氣泡宣言（頭上顯示）<input id="bt" maxlength="30" value="${esc(m.bubble_text)}"></label>
    <label>模式<select id="md"><option value="person" ${m.mode === 'person' ? 'selected' : ''}>個人</option><option value="vehicle" ${m.mode === 'vehicle' ? 'selected' : ''}>車輛（車友模式）</option><option value="device" ${m.mode === 'device' ? 'selected' : ''}>裝置（筆電、平板、展示機…）</option></select></label>
    <label>車款（車友模式顯示，不含車牌）<input id="cm" maxlength="40" value="${esc(m.car_model)}"></label>
    <label>車隊 / 社團<input id="cl2" maxlength="20" value="${esc(m.club)}"></label>
    <button class="btn p wide" id="sp">儲存</button></div>
    <div class="card"><div class="li" id="gfr"><div class="t"><b>好友</b><span>好友在雷達上會顯示閃爍的黃色圓點</span></div><span id="gfrn"></span><span>›</span></div></div>
    <div class="card"><div class="li" id="gb"><div class="t"><b>信標模式（顯示我的定位碼）</b><span>讓別人的鏡頭精準辨識你或這台裝置</span></div><span>›</span></div>
      <div class="li" id="gcodes"><div class="t"><b>建築、樓層與定位碼</b><span>建立大樓/房屋、列印樓層碼、車貼碼、裝置碼</span></div><span>›</span></div>
      <div class="li" id="gsos"><div class="t"><b style="color:#e53935">緊急求救 SOS</b><span>也可在雷達畫面長按左下角紅色 SOS 3 秒</span></div><span>›</span></div>
      <div class="sw"><span><b>救援志工模式</b><br><span class="small">附近 5 公里有人求救時，App 開啟中會響鈴提醒</span></span><input type="checkbox" id="srs" ${m.rescuer ? 'checked' : ''}></div></div>
    <div class="card"><div class="li" id="gz"><div class="t"><b>屏蔽區（住家、公司…）</b><span>在這些地點內，你的位置完全不公開、不記錄</span></div><span>›</span></div></div>
    <div class="card"><b>測試工具</b>
      <p class="small">只有一支手機時，可召喚 4 位會走動、會自動回訊息的示範假人（只有你看得到，1 小時後自動消失）。</p>
      <div class="row"><button class="btn p" id="ds">在我前方召喚示範假人</button><button class="btn" id="dc">清除</button></div>
      ${EMBED ? '<p class="small">App 版的人車偵測、UWB、藍牙與步態比對都由手機原生執行，無需設定；狀態請看「連線診斷」。</p>' : `      <div class="sw"><span><b>人車偵測（實驗）</b><br><span class="small">用手機運算辨識畫面中的人與車，把氣泡固定在頭頂；需下載約 5MB 模組</span></span><input type="checkbox" id="dt" ${S.detect ? 'checked' : ''}></div>
      <label>方向校正（指南針偏差時調整）：<span id="cyv">${S.calib.yaw}°</span><input type="range" id="cy" min="-40" max="40" step="1" value="${S.calib.yaw}"></label>
      <label>鏡頭視角校正（氣泡左右擴散太大或太小時調整）：<span id="cfv">${S.calib.fov}°</span><input type="range" id="cf" min="50" max="85" step="1" value="${S.calib.fov}"></label>
`}
    </div>
    <div class="card"><div class="li" id="dg"><div class="t"><b>連線診斷</b><span>看不到別人時，用這裡找出原因</span></div><span>›</span></div></div>
    <div class="card"><div class="row"><button class="btn" id="lo">登出</button><button class="btn d" id="da">刪除帳號</button></div>
    <p class="small">黃金瞳測試版 ${APPV ? `App ${esc(APPV)} · 網站 ${VER}` : VER} · ${esc(m.email)}</p></div>`;
  openSheet(h, 'me');
  $('#sv').onchange = async ev => { try { S.me = await api('update_profile', { is_visible: ev.target.checked ? 1 : 0 }); updVis(); doSync(); } catch (e) { toast(e.message); } };
  $('#sd').onchange = async ev => { try { S.me = await api('update_profile', { allow_dm: ev.target.checked ? 1 : 0 }); toast('已更新'); } catch (e) { toast(e.message); } };
  $('#sp').onclick = async () => { try { S.me = await api('update_profile', { nickname: $('#nk').value.trim(), bubble_text: $('#bt').value.trim(), mode: $('#md').value, car_model: $('#cm').value.trim(), club: $('#cl2').value.trim() }); toast('已儲存，附近的人幾秒內會看到更新'); } catch (e) { toast(e.message); } };
  $('#gz').onclick = openZones;
  if ($('#shn')) $('#shn').onchange = ev => { S.showNearby = ev.target.checked; store.set('showNearby', S.showNearby); postNative({ type: 'show_nearby', on: S.showNearby }); toast(S.showNearby ? '已顯示附近清單、店家與大樓' : '已隱藏附近清單、店家與大樓'); };
  $('#gfr').onclick = openFriends;
  api('friends').then(f => { if (f.received.length && $('#gfrn')) $('#gfrn').innerHTML = `<span class="pill">${f.received.length} 個邀請</span>`; }).catch(() => {});
  $('#gb').onclick = openBeacon; $('#gcodes').onclick = openCodes; $('#gsos').onclick = () => openSosIntro();
  $('#srs').onchange = async ev => { try { S.me = await api('update_profile', { rescuer: ev.target.checked ? 1 : 0 }); toast(S.me.rescuer ? '已開啟救援志工模式' : '已關閉救援志工模式'); } catch (e) { toast(e.message); } };
  $('#dg').onclick = openDiag;
  $('#ds').onclick = async () => { if (!S.pos) return toast('還沒有取得 GPS 位置'); try { const r = await api('demo_spawn', { lat: S.pos.lat, lon: S.pos.lon, heading: Math.round(camYaw()) }); if (!S.me.is_visible) { S.me = await api('update_profile', { is_visible: 1 }); updVis(); } toast(`已召喚 ${r.bots} 位示範假人${r.merchant ? '和 1 家示範店家' : ''}，請看手機正前方`); await doSync(); closeSheet(); } catch (e) { toast(e.message); } };
  $('#dc').onclick = async () => { try { await api('demo_clear'); toast('已清除示範假人'); doSync(); } catch (e) { toast(e.message); } };
  if ($('#dt')) $('#dt').onchange = ev => { S.detect = ev.target.checked; store.set('detect2', S.detect); if (S.detect) loadDetector(); else dets = []; };
  if ($('#cy')) $('#cy').oninput = ev => { S.calib.yaw = +ev.target.value; $('#cyv').textContent = S.calib.yaw + '°'; store.set('calib', S.calib); };
  if ($('#cf')) $('#cf').oninput = ev => { S.calib.fov = +ev.target.value; $('#cfv').textContent = S.calib.fov + '°'; store.set('calib', S.calib); };
  $('#lo').onclick = async () => { try { await api('logout'); } catch {} logoutLocal(); closeSheet(); };
  $('#da').onclick = () => {
    const box = document.createElement('div'); box.className = 'card';
    box.innerHTML = '<b>刪除帳號</b><p class="small">會永久刪除你的帳號、位置、屏蔽區、對話與評論，無法復原。請輸入密碼確認。</p><input class="in" type="password" autocomplete="current-password" placeholder="密碼"><div class="row"><button class="btn d">永久刪除</button><button class="btn">取消</button></div>';
    body.appendChild(box); box.scrollIntoView({ block: 'end' });
    const [ok, no] = $$('button', box);
    ok.onclick = async () => { try { await api('delete_account', { password: $('input', box).value }); toast('帳號已刪除'); logoutLocal(); closeSheet(); } catch (e) { toast(e.message); } };
    no.onclick = () => box.remove();
  };
}
async function openFriends() {
  openSheet(`<div class="sh-h"><button class="back" aria-label="返回">‹</button><h3>好友</h3><button class="x" aria-label="關閉">×</button></div><div id="frb">載入中…</div>`, 'friends');
  $('.back', body).onclick = openMe;
  try {
    const f = await api('friends');
    const li = (u, btns) => `<div class="li" style="cursor:default"><div class="av-l" style="width:40px;height:40px;font-size:16px;background:${KC[u.mode] || KC.person}">${esc([...(u.nickname || '?')][0])}</div><div class="t"><b>${esc(u.nickname)}${u.online ? ' <span class="small" style="color:#1b7a3a">● 在線</span>' : ''}</b><span>${esc(u.text || '')}</span></div>${btns}</div>`;
    let h = '';
    if (f.received.length) h += '<div class="card"><b>收到的好友邀請</b>' + f.received.map(u => li(u, `<button class="btn p" data-fa="${u.id}">接受</button><button class="btn" data-fd="${u.id}">婉拒</button>`)).join('') + '</div>';
    h += '<div class="card"><b>我的好友（' + f.friends.length + '）</b>' + (f.friends.map(u => li(u, `<button class="btn" data-fx="${u.id}">刪除</button>`)).join('') || '<p class="small">還沒有好友。在雷達上點別人的氣泡 →「加為好友」。</p>') + '</div>';
    if (f.sent.length) h += '<div class="card"><b>等待對方確認</b>' + f.sent.map(u => li(u, `<button class="btn" data-fx="${u.id}">取消</button>`)).join('') + '</div>';
    $('#frb').innerHTML = h;
    const go = (a, p, m) => async ev => { const id = +ev.target.dataset[Object.keys(ev.target.dataset)[0]]; try { await api(a, { id, ...p }); toast(m); postNative({ type: 'friend', id, state: a }); openFriends(); } catch (e) { toast(e.message); } };
    $$('[data-fa]', body).forEach(b => b.onclick = go('friend_respond', { accept: 1 }, '你們已成為好友'));
    $$('[data-fd]', body).forEach(b => b.onclick = go('friend_respond', { accept: 0 }, '已婉拒'));
    $$('[data-fx]', body).forEach(b => b.onclick = go('friend_remove', {}, '已移除'));
  } catch (e) { $('#frb').textContent = e.message; }
}
async function openDiag() {
  openSheet(`<div class="sh-h"><button class="back" aria-label="返回">‹</button><h3>連線診斷</h3><button class="x" aria-label="關閉">×</button></div><div id="dgb">檢查中…</div><button class="btn wide" id="dgr">重新檢查</button>`, 'diag');
  $('.back', body).onclick = openMe; $('#dgr').onclick = openDiag;
  const row = (ok, t, sub) => `<div class="li" style="cursor:default"><span style="font-size:20px;color:${ok === true ? '#1b7a3a' : ok === false ? '#c0392b' : '#b07d10'}">${ok === true ? '✓' : ok === false ? '✗' : '!'}</span><div class="t"><b>${esc(t)}</b>${sub ? `<span style="white-space:normal">${esc(sub)}</span>` : ''}</div></div>`;
  let h = '<div class="card"><b>這支手機</b>';
  if (EMBED && S.native) {
    const n = S.native;
    (n.rows || []).forEach(r => { h += row(r.ok, r.t, r.s || ''); });
    h += '</div>';
    if (n.peers && n.peers.length) h += '<div class="card"><b>附近用戶的定位方式</b>' + n.peers.map(p => row(p.ok, p.t, p.s || '')).join('') + '</div>';
    if (n.perf && n.perf.length) h += '<div class="card"><b>效能</b>' + n.perf.map(p => row(p.ok, p.t, p.s || '')).join('') + '</div>';
    $('#dgb').innerHTML = h + '<div class="card">查詢伺服器中…</div>';
  } else {
  h += row(!!S.pos, S.pos ? `GPS 已定位（誤差 ±${Math.round(S.acc)}m）` : '尚未取得 GPS', S.pos ? (S.acc > 30 ? '誤差偏大，室內常見；到窗邊或戶外會改善' : '') : '請確認已允許位置與「精確位置」，否則你的位置不會上傳，別人看不到你');
  h += row(S.oriOK ? true : null, S.oriOK ? '方向感測正常' : '沒有方向感測', S.oriOK ? '' : 'iPhone 需在詢問時允許「動作與方向」');
  h += row(!!camStream, camStream ? '相機正常' : '沒有相機畫面');
  h += row(S.syncErr ? false : S.lastSync ? true : null, S.syncErr ? '同步失敗：' + S.syncErr : S.lastSync ? `與伺服器同步正常（${Math.round((Date.now() - S.lastSync) / 1000)} 秒前）` : '尚未同步');
  h += row(detector ? true : null, detector ? '人車偵測已啟用' : S.detect ? '人車偵測載入中…' : '人車偵測未啟用', detector ? '' : (S.detErr ? '載入失敗：' + S.detErr : '開啟後，把鏡頭對準對方，氣泡就能固定在對方頭上'));
  h += '</div>';
  $('#dgb').innerHTML = h + '<div class="card">查詢伺服器中…</div>';
  }
  try {
    const t0 = performance.now(); const d = await api('diag', S.pos ? { lat: S.pos.lat, lon: S.pos.lon } : {}); const one = performance.now() - t0;
    let g = '<div class="card"><b>伺服器</b>';
    const avg = a => a.length ? a.reduce((x, y) => x + y, 0) / a.length : null;
    const nt = S.native && S.native.net, na = nt ? (nt.median ?? nt.avg) : avg(NET.n), ns = nt ? nt.srv : avg(NET.srv);
    if (na != null) g += row(na < 300 ? true : na < 800 ? null : false, `伺服器回應時間：${nt && nt.median != null ? '中位數' : '平均'} ${Math.round(na)} ms`, `${nt ? `App 最近 ${nt.count} 次同步：最快 ${Math.round(nt.min)} ms、最慢 ${Math.round(nt.max)} ms` : `本次診斷 ${Math.round(one)} ms`}${ns != null ? `；其中主機處理約 ${Math.round(ns)} ms，其餘約 ${Math.max(0, Math.round(na - ns))} ms 是網路往返` : ''}。300 ms 以下流暢、800 ms 以上會明顯延遲`);
    if (EMBED && S.native && S.native.app_ver && d.version && !String(d.version).startsWith(S.native.app_ver)) g += row(false, `網站版本 ${d.version} 與 App ${S.native.app_ver} 不一致`, '請執行「VPS工具_黃金瞳.bat」選 2 更新網站');
    g += row(!!d.me.is_visible, d.me.is_visible ? `你的雷達已公開（帳號：${d.me.nickname}，ID ${d.me.id}）` : '你目前是隱身', d.me.is_visible ? '' : '隱身時別人看不到你，你也看不到別人');
    g += row(d.me.published ? true : false, d.me.published ? `伺服器有你的位置（${d.me.pos_age} 秒前更新）` : '伺服器上沒有你的位置', d.me.published ? '' : (d.me.in_zone ? `因為你在屏蔽區「${d.me.in_zone}」內` : 'App 需要在前景執行，且已取得 GPS'));
    g += row(d.online_total > 1 ? true : false, `全站目前在線公開：${d.online_total} 人`, d.online_total <= 1 ? '只有你自己在線 → 對方的手機沒有上傳位置：請對方確認已按「允許並開始」、雷達為「探索中」、App 在前景、已取得 GPS，且不在屏蔽區內' : '');
    g += row(d.nearby.length ? true : null, `${d.radius_m} 公尺內可見：${d.nearby.length} 人`, '');
    g += d.nearby.map(n => `<div class="small" style="padding:4px 0 4px 34px">${esc(n.nickname)}（ID ${n.id}）· 約 ${Math.round(n.dist)}m · 對方 GPS ±${Math.round(n.acc)}m · ${n.age} 秒前</div>`).join('');
    if (d.hidden_nearby) g += row(false, `${d.hidden_nearby} 人因封鎖而互相不可見`, '');
    g += '</div>';
    $('#dgb').innerHTML = h + g;
  } catch (e) { $('#dgb').innerHTML = h + `<div class="card">${row(false, '無法連線伺服器', e.message)}</div>`; }
}
async function openZones() {
  openSheet(`<div class="sh-h"><button class="back" aria-label="返回">‹</button><h3>屏蔽區</h3><button class="x" aria-label="關閉">×</button></div><p class="sub">人在屏蔽區範圍內時，你不會出現在任何人的雷達上，伺服器也不保存你的位置。離開範圍後恢復精確顯示。最多 10 個。</p><div id="zl">載入中…</div>
    <div class="card"><b>新增屏蔽區</b>
      <label>名稱<input id="zn" maxlength="20" placeholder="住家、公司、學校…"></label>
      <label>半徑<select id="zr"><option value="100">100 公尺</option><option value="200" selected>200 公尺</option><option value="300">300 公尺</option><option value="500">500 公尺</option><option value="1000">1 公里</option></select></label>
      <button class="btn p wide" id="zh">以我目前的位置為中心新增</button>
      <details style="margin-top:10px"><summary class="small">改用座標輸入（可在 Google 地圖長按地點取得）</summary>
        <label>緯度<input id="zla" inputmode="decimal" placeholder="25.033964"></label><label>經度<input id="zlo" inputmode="decimal" placeholder="121.564468"></label>
        <button class="btn wide" id="zc">以輸入的座標新增</button></details>
    </div>`, 'zones');
  $('.back', body).onclick = openMe;
  const render = zs => {
    $('#zl').innerHTML = zs.length ? zs.map(z => { const d = S.pos ? haversine(S.pos.lat, S.pos.lon, z.lat, z.lon) : null; return `<div class="card"><div class="row" style="margin:0"><div style="flex:1"><b>${esc(z.name)}</b><div class="small">半徑 ${z.radius_m}m${d != null ? ' · ' + (d <= z.radius_m ? '你目前在此區內' : '距離 ' + Math.round(d) + 'm') : ''}</div></div><button class="btn d" data-zd="${z.id}">刪除</button></div></div>`; }).join('') : '<p class="small">尚未設定屏蔽區。</p>';
    $$('[data-zd]', body).forEach(b => b.onclick = async () => { try { render(await api('zone_delete', { id: +b.dataset.zd })); doSync(); } catch (e) { toast(e.message); } });
  };
  const add = async (lat, lon) => { const name = $('#zn').value.trim(); if (!name) return toast('請輸入名稱'); try { render(await api('zone_add', { name, lat, lon, radius_m: +$('#zr').value })); $('#zn').value = ''; toast('已新增屏蔽區'); doSync(); } catch (e) { toast(e.message); } };
  $('#zh').onclick = () => S.pos ? add(S.pos.lat, S.pos.lon) : toast('還沒有取得 GPS 位置');
  $('#zc').onclick = () => { const la = parseFloat($('#zla').value), lo = parseFloat($('#zlo').value); if (!isFinite(la) || !isFinite(lo)) return toast('請輸入正確的經緯度'); add(la, lo); };
  try { render(await api('zones')); } catch (e) { $('#zl').textContent = e.message; }
}

// =====================================================================
//  黃金瞳 1.0：GE-Code 定位碼、樓層、信標模式、緊急求救、救援引導
// =====================================================================
const ACT = { merchant: '看評論', building: '看樓層', sos: '前往協助', floor: '設為我的樓層', house: '看資訊' };
const isIOS = /iP(hone|ad|od)/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
function floorDiff(e) {
  const pl = S.sync && S.sync.place;
  if (!pl || pl.floor == null || e.floor == null || e.building_id !== pl.building_id) return '';
  const df = e.floor - pl.floor; return df === 0 ? '（同樓層）' : df > 0 ? `（往上 ${df} 層）` : `（往下 ${-df} 層）`;
}

// ---------------- 版本更新提示 ----------------
let updShown = false;
function checkVersion(v) {
  if (!v || updShown) return;
  const sv = String(v).split('-')[0];
  if (sv !== VER) { updShown = true; const b = $('#upd'); b.hidden = false; b.textContent = `有新版本 ${sv}（目前 ${VER}），點此立即更新`; }
}
$('#upd').onclick = async () => {
  try { if ('caches' in window) for (const k of await caches.keys()) await caches.delete(k); const r = await navigator.serviceWorker?.getRegistration(); if (r) await r.update(); } catch {}
  location.reload();
};

// ---------------- 同步後處理：救援提醒、SOS 計數 ----------------
const seenSos = new Set(store.get('seenSos', []));
function afterSync(d) {
  checkVersion(d.version);
  const sos = d.entities.filter(e => e.kind === 'sos' && !e.stale);
  const rb = $('#rbadge'); rb.hidden = !sos.length; rb.textContent = sos.length;
  const fresh = sos.filter(e => !seenSos.has(e.ref));
  if (fresh.length) {
    fresh.forEach(e => seenSos.add(e.ref)); store.set('seenSos', [...seenSos].slice(-200));
    if (S.me && S.me.rescuer) {
      try { navigator.vibrate && navigator.vibrate([400, 200, 400, 200, 400]); } catch {}
      alertBeep();
      toast(`⚠ 附近 ${Math.round(fresh[0].dist)} 公尺有人求救：${fresh[0].text}`, 6000);
    }
  }
  if (S.sos.active && d.my_sos == null && S.sos.serverId) { /* 伺服器已結束（例如其他裝置解除） */ }
}
function alertBeep() {
  try { const c = GESonic.unlock(), o = c.createOscillator(), g = c.createGain(); o.frequency.value = 1760; o.type = 'square'; g.gain.value = 0.25; o.connect(g); g.connect(c.destination); o.start(); [0, .25, .5].forEach(t => { g.gain.setValueAtTime(.25, c.currentTime + t); g.gain.setValueAtTime(0, c.currentTime + t + .15); }); o.stop(c.currentTime + .7); } catch {}
}

// ---------------- GE-Code 掃描 ----------------
const scanCv = document.createElement('canvas'), sctx = scanCv.getContext('2d', { willReadFrequently: true });
let lastScan = 0, scanMs = 0; const codeHits = {}, codeInfo = new Map(), resolveQ = new Set(); let resolveTimer = null;
const autoFloorAt = {};
function scanCodes(now) {
  const res = { byEntity: {}, transient: [] };
  if (camStream && vid.readyState >= 2 && now - lastScan > Math.max(150, scanMs * 2.5)) {
    lastScan = now; const t0 = performance.now();
    try { doScan(); } catch (e) { /* 單幀失敗忽略 */ }
    scanMs = performance.now() - t0;
  }
  for (const k of Object.keys(codeHits)) {
    const h = codeHits[k], code = +k;
    if (now - h.t > 900) { delete codeHits[k]; continue; }
    const info = codeInfo.get(code);
    ctx.strokeStyle = info && info.found ? '#ffd34d' : '#ffffffaa'; ctx.lineWidth = 3; ctx.beginPath();
    h.q.forEach((p, i) => i ? ctx.lineTo(p[0], p[1]) : ctx.moveTo(p[0], p[1])); ctx.closePath(); ctx.stroke();
    if (!info) continue;
    if (!info.found) { ctx.fillStyle = '#fff'; ctx.font = '12px sans-serif'; ctx.fillText('無效或已過期的定位碼', h.q[0][0], h.q[0][1] - 6); continue; }
    const top = Math.min(...h.q.map(p => p[1])), cx = h.q.reduce((a, p) => a + p[0], 0) / 4;
    const anchor = { u: cx, v: top - 10, info, code, estD: Math.max(0.5, focalPx() * 0.15 / Math.max(10, h.size)) }; // 以 15 cm 碼估距
    if (info.entity_id && S.entities.some(e => e.id === info.entity_id)) res.byEntity[info.entity_id] = anchor; else res.transient.push(anchor);
    if (info.kind === 'floor') autoFloor(info, code);
  }
  return res;
}
function doScan() {
  const vw = vid.videoWidth, vh = vid.videoHeight; if (!vw || !vh) return;
  const s = Math.max(VW / vw, VH / vh) * S.zoom;            // 每個影像像素在螢幕上的大小
  const visW = Math.min(vw, VW / s), visH = Math.min(vh, VH / s);
  const sx = (vw - visW) / 2, sy = (vh - visH) / 2;
  const tw = Math.min(640, Math.round(visW)), sc = tw / visW, th = Math.round(visH * sc);
  if (scanCv.width !== tw || scanCv.height !== th) { scanCv.width = tw; scanCv.height = th; }
  sctx.drawImage(vid, sx, sy, visW, visH, 0, 0, tw, th);
  const g = GECode.toGray(sctx.getImageData(0, 0, tw, th).data, tw, th);
  const now = performance.now();
  for (const f of GECode.detect(g, tw, th)) {
    const q = f.corners.map(([x, y]) => { const vx = sx + x / sc, vy = sy + y / sc; let u = (vx - vw / 2) * s + VW / 2; const v = (vy - vh / 2) * s + VH / 2; if (S.front) u = VW - u; return [u, v]; });
    codeHits[f.id] = { q, t: now, size: f.size / sc * s };
    const ci = codeInfo.get(f.id);
    if (!ci || Date.now() - ci.t > (ci.found ? 60000 : 15000)) queueResolve(f.id);
  }
}
function queueResolve(code) {
  resolveQ.add(code); if (resolveTimer) return;
  resolveTimer = setTimeout(async () => {
    const codes = [...resolveQ]; resolveQ.clear(); resolveTimer = null;
    codes.forEach(c => { if (!codeInfo.has(c)) codeInfo.set(c, { found: false, pending: true, t: Date.now() }); });
    try { const r = await api('code_resolve', { codes }); r.forEach(x => codeInfo.set(x.code, { ...x, t: Date.now() })); }
    catch { codes.forEach(c => codeInfo.delete(c)); }
  }, 250);
}
function codeEntity(a) {
  const i = a.info, kind = i.kind === 'floor' || i.kind === 'house' ? 'building' : i.kind;
  const text = i.kind === 'floor' ? '點一下設定為我目前的樓層' : i.private ? '車主目前未公開' : i.building ? (i.building.kind === 'house' ? '房屋' : '大樓') + ' · ' + i.building.floors_above + ' 層' : '已由定位碼確認';
  return { id: 'code' + a.code, kind, name: i.label || '定位碼', text, codeInfo: i, floor_label: i.floor != null ? (i.floor < 0 ? 'B' + -i.floor : i.floor + 'F') : '' };
}
async function autoFloor(info, code) {
  const pl = S.sync && S.sync.place;
  if (pl && pl.building_id === info.ref && pl.floor === info.floor && pl.src === 'code') return;
  if (autoFloorAt[code] && Date.now() - autoFloorAt[code] < 20000) return;
  autoFloorAt[code] = Date.now();
  try { const r = await api('floor_set', { building_id: info.ref, floor: info.floor, src: 'code', alt: S.alt, alt_acc: S.altAcc }); toast(`📍 已定位：${r.name} ${r.label}（掃描樓層碼）`); try { navigator.vibrate && navigator.vibrate(80); } catch {} doSync(); } catch (e) { toast(e.message); }
}
function openCodeInfo(i) {
  if (i.kind === 'floor' || i.kind === 'building' || i.kind === 'house') return openBuilding(i.ref);
  if (i.kind === 'merchant') return openMerchant(i.ref);
  if (i.private) return openSheet(head(i.label) + '<p class="sub">這是一個黃金瞳車貼定位碼，但車主目前沒有公開，因此不顯示任何身分資訊。</p>', 'code');
  const e = S.entities.find(x => x.id === i.entity_id);
  if (e) return openPerson(e);
  openPerson({ id: i.entity_id, kind: i.kind === 'device' ? 'device' : i.kind, ref: i.ref, name: i.label, text: i.user ? i.user.bubble_text : '', acc: 0, lat: S.pos ? S.pos.lat : 0, lon: S.pos ? S.pos.lon : 0, club: i.user ? i.user.club : '' });
}

// ---------------- 信標模式：螢幕顯示我的動態定位碼（＋聲波） ----------------
let beacon = { on: false, timer: null, code: null, sonic: false, lock: null };
async function wakeLock(on, holder) {
  try {
    if (on && 'wakeLock' in navigator && !holder.lock) { holder.lock = await navigator.wakeLock.request('screen'); }
    if (!on && holder.lock) { await holder.lock.release(); holder.lock = null; }
  } catch {}
}
async function openBeacon() {
  if (EMBED) sheet.classList.remove('open'); else closeSheet(); const ov = $('#beacon'); ov.hidden = false; beacon.on = true;
  await wakeLock(true, beacon);
  const draw = async () => {
    try {
      const c = await api('code_mine'); beacon.code = c;
      const cv2 = $('#bcv'), side = Math.floor(Math.min(innerWidth - 24, innerHeight * 0.62));
      cv2.width = cv2.height = side * 2; cv2.style.width = cv2.style.height = side + 'px';
      GECode.draw(cv2.getContext('2d'), c.code, 0, 0, side * 2, 1);
      $('#bname').textContent = (S.me && S.me.nickname) || '';
      $('#binfo').textContent = `定位碼 #${String(c.code).padStart(8, '0')} · 聲波 ID ${c.sonic_id} · ${Math.round(c.rotate_in / 60)} 分鐘後自動更換`;
      if (beacon.sonic) GESonic.startBeacon(c.sonic_id);
      clearTimeout(beacon.timer); beacon.timer = setTimeout(() => beacon.on && draw(), (c.rotate_in + 2) * 1000);
    } catch (e) { $('#binfo').textContent = '無法取得定位碼：' + e.message; }
  };
  $('#bsonic').classList.toggle('on', beacon.sonic);
  draw();
}
$('#bclose').onclick = () => { if (EMBED && !(S.sos && S.sos.active)) setTimeout(() => postNative({ type: 'close' }), 50); beacon.on = false; clearTimeout(beacon.timer); $('#beacon').hidden = true; if (!S.sos.active || !S.sos.tools.sonic) GESonic.stopBeacon(); beacon.sonic = false; wakeLock(false, beacon); };
$('#bsonic').onclick = () => { beacon.sonic = !beacon.sonic; $('#bsonic').classList.toggle('on', beacon.sonic); if (beacon.sonic && beacon.code) { GESonic.unlock(); GESonic.startBeacon(beacon.code.sonic_id); toast('聲波信標已開啟（18～19.8 kHz，大多數人聽不到）'); } else GESonic.stopBeacon(); };

// ---------------- 建築 / 樓層 / 定位碼管理 ----------------
const FL = f => f == null ? '' : f < 0 ? 'B' + -f : f + 'F';
async function openBuilding(id) {
  openSheet(head('建築') + '<div id="bd">載入中…</div>', 'building');
  try {
    const b = await api('building', { id });
    $('.sh-h h3', body).textContent = b.name;
    const pl = S.sync && S.sync.place;
    const d = S.pos ? Math.round(haversine(S.pos.lat, S.pos.lon, b.lat, b.lon)) : null;
    let h = `<p class="sub">${b.kind === 'house' ? '房屋' : '大樓'} · 地上 ${b.floors_above} 層${b.floors_below ? '、地下 ' + b.floors_below + ' 層' : ''}${d != null ? ' · 距離約 ' + d + 'm' : ''}${b.address ? ' · ' + esc(b.address) : ''}</p>`;
    h += `<p class="small">你目前：${pl && pl.building_id === b.id ? `<b>${esc(pl.floor_label || '樓層未知')}</b>（${pl.src === 'code' ? '掃描樓層碼' : pl.src === 'gps' ? 'GPS 高度推估' : '手動設定'}）` : '不在這棟建築內'}。點樓層右側「我在這層」可手動設定，掃描該層的樓層碼最準確。</p>`;
    if (b.unknown_floor.sos.length) h += b.unknown_floor.sos.map(s => sosCard(s, '樓層未知')).join('');
    h += b.floors.map(f => {
      const here = pl && pl.building_id === b.id && pl.floor === f.floor;
      return `<div class="card fl-row ${here ? 'here' : ''}"><div class="row" style="margin:0"><b class="fl">${f.label}</b><span style="flex:1" class="small">${f.people.length ? f.people.length + ' 人' : ''}${f.merchants.length ? ' · ' + f.merchants.map(m => esc(m.name)).join('、') : ''}${f.sos.length ? ' · <b style="color:#e53935">' + f.sos.length + ' 則求救</b>' : ''}</span>${here ? '<span class="badge">你在這層</span>' : `<button class="btn" data-fs="${f.floor}">我在這層</button>`}</div>
        ${f.people.length ? `<div class="chips">${f.people.map(p => `<button data-pu="${p.id}">${esc(p.nickname)}${p.src === 'code' ? ' ✓' : ''}</button>`).join('')}</div>` : ''}
        ${f.sos.map(s => sosCard(s, f.label)).join('')}</div>`;
    }).join('');
    if (b.mine) {
      h += `<div class="card"><b>這棟建築的定位碼（${b.codes.length}）</b><p class="small">把樓層碼貼在各樓層電梯口、樓梯間；建築碼貼在大門。列印尺寸建議 15 cm 以上。</p>
        <a class="btn p wide" target="_blank" href="${printUrl(b.codes.map(c => [c.code, c.label]))}">列印全部定位碼</a></div>`;
    }
    $('#bd').innerHTML = h;
    $$('[data-fs]', body).forEach(x => x.onclick = async () => { try { const r = await api('floor_set', { building_id: b.id, floor: +x.dataset.fs, src: 'manual' }); toast(`已設定：${r.name} ${r.label}`); await doSync(); openBuilding(id); } catch (e) { toast(e.message); } });
    $$('[data-pu]', body).forEach(x => x.onclick = () => { const e = S.entities.find(y => y.id === 'u' + x.dataset.pu); if (e) openPerson(e); });
    $$('[data-sos]', body).forEach(x => x.onclick = () => openSosDetail(+x.dataset.sos));
  } catch (e) { $('#bd').textContent = e.message; }
}
function sosCard(s, fl) {
  return `<div class="card sos-card" data-sos="${s.id}"><b>🆘 ${esc(s.nickname)}</b> <span class="small">${fl}${s.trapped ? ' · 受困' : ''}${s.injured ? ' · 受傷' : ''} · ${s.people} 人 · ${s.stale ? '最後訊號 ' + Math.round(s.age / 60) + ' 分鐘前' : '求救中'}</span>${s.note ? `<div class="small">${esc(s.note)}</div>` : ''}</div>`;
}
function printUrl(list) { return 'print.html#' + encodeURIComponent(JSON.stringify(list)); }
async function openCodes() {
  openSheet(`<div class="sh-h"><button class="back" aria-label="返回">‹</button><h3>建築、樓層與定位碼</h3><button class="x" aria-label="關閉">×</button></div>
    <div class="card"><b>在目前位置建立建築</b><p class="small">站在建築大門口建立。會自動產生建築碼與每一層的樓層碼。</p>
      <label>名稱<input id="bn" maxlength="40" placeholder="例如：信義大樓、我家"></label>
      <label>類型<select id="bk"><option value="building">大樓</option><option value="house">房屋 / 透天</option></select></label>
      <div class="row"><label style="flex:1">地上樓層<input id="ba" type="number" min="1" max="200" value="5"></label><label style="flex:1">地下樓層<input id="bb" type="number" min="0" max="20" value="0"></label><label style="flex:1">每層高度 m<input id="bh" type="number" min="2.4" max="8" step="0.1" value="3.2"></label></div>
      <label>建築範圍半徑<select id="br"><option value="20">20 公尺</option><option value="40" selected>40 公尺</option><option value="80">80 公尺</option></select></label>
      <label>地址（選填）<input id="bad" maxlength="100"></label>
      <button class="btn p wide" id="bcr">建立並產生樓層碼</button></div>
    <div class="card"><b>我的固定定位碼</b><p class="small">車貼碼貼在後擋風玻璃（不含車牌資訊，車主隱身時掃到只會顯示「未公開車輛」）；裝置碼可貼在筆電、平板背面。</p>
      <div class="row"><button class="btn" id="cveh">產生車貼碼</button><button class="btn" id="cdev">產生裝置碼</button></div><div id="cl3">載入中…</div></div>`, 'codes');
  $('.back', body).onclick = openMe;
  const load = async () => {
    try {
      const list = await api('codes');
      const KN = { vehicle: '車貼', device: '裝置', building: '建築', house: '房屋', floor: '樓層', merchant: '店家' };
      $('#cl3').innerHTML = list.length ? `<a class="btn p wide" target="_blank" href="${printUrl(list.map(c => [c.code, c.label]))}">列印全部（${list.length}）</a>` + list.map(c => `<div class="li" style="cursor:default"><div class="t"><b>${esc(c.label)}</b><span>${KN[c.kind] || c.kind} · #${String(c.code).padStart(8, '0')}</span></div><a class="btn" target="_blank" href="${printUrl([[c.code, c.label]])}">列印</a><button class="btn d" data-cd="${c.code}">刪除</button></div>`).join('') : '<p class="small">尚未產生任何定位碼。</p>';
      $$('[data-cd]', body).forEach(x => x.onclick = async () => { try { await api('code_delete', { code: +x.dataset.cd }); load(); } catch (e) { toast(e.message); } });
    } catch (e) { $('#cl3').textContent = e.message; }
  };
  $('#cveh').onclick = async () => { try { await api('code_create', { kind: 'vehicle' }); toast('已產生車貼碼'); load(); } catch (e) { toast(e.message); } };
  $('#cdev').onclick = async () => { try { await api('code_create', { kind: 'device', label: (S.me && S.me.nickname) + ' 的裝置' }); toast('已產生裝置碼'); load(); } catch (e) { toast(e.message); } };
  $('#bcr').onclick = async () => {
    if (!S.pos) return toast('還沒有取得 GPS 位置'); const name = $('#bn').value.trim(); if (!name) return toast('請輸入名稱');
    try { const r = await api('building_create', { name, kind: $('#bk').value, floors_above: +$('#ba').value, floors_below: +$('#bb').value, floor_h: +$('#bh').value, radius_m: +$('#br').value, address: $('#bad').value.trim(), lat: S.pos.lat, lon: S.pos.lon, make_floor_codes: true }); toast('已建立，並產生每一層的樓層碼'); await doSync(); openBuilding(r.id); } catch (e) { toast(e.message); }
  };
  load();
}

// ---------------- 緊急求救 SOS ----------------
S.sos = store.get('sosState', null) || { active: false, details: { people: 1, injured: 0, trapped: 0, note: '' }, tools: {}, since: 0 };
S.sos.tools = {}; // 重新開啟 App 時，閃爍、警報等需使用者重新點選（瀏覽器規定）
let sosTimer = null, sosHold = null, strobeTimer = null;
const sosBtn = $('#sosBtn');
function sosRipple() {
  const r = document.createElement('span'); r.className = 'sosrip'; sosBtn.parentNode.appendChild(r);
  const b = sosBtn.getBoundingClientRect(), p = sosBtn.parentNode.getBoundingClientRect();
  r.style.left = (b.left - p.left + b.width / 2) + 'px'; r.style.top = (b.top - p.top + b.height / 2) + 'px';
  setTimeout(() => r.remove(), 1000);
}
let sosRipT = null;
function holdStart(ev) {
  ev.preventDefault(); try { sosBtn.setPointerCapture(ev.pointerId); } catch {}
  if (sosHold) return;
  const t0 = Date.now(); try { GESonic.unlock(); } catch {}
  try { navigator.vibrate && navigator.vibrate(30); } catch {}
  sosBtn.classList.add('holding'); sosRipple(); sosRipT = setInterval(sosRipple, 450);
  sosHold = setInterval(() => {
    const p = Math.min(1, (Date.now() - t0) / 3000); sosBtn.style.setProperty('--p', (p * 360) + 'deg');
    if (p >= 1) { holdEnd(); sosBtn.dataset.fired = '1'; try { navigator.vibrate && navigator.vibrate(300); } catch {} startSOS(); }
  }, 30);
}
function holdEnd() { clearInterval(sosHold); sosHold = null; clearInterval(sosRipT); sosRipT = null; sosBtn.classList.remove('holding'); sosBtn.style.setProperty('--p', '0deg'); }
sosBtn.addEventListener('pointerdown', holdStart); ['pointerup', 'pointercancel'].forEach(t => sosBtn.addEventListener(t, holdEnd));
sosBtn.addEventListener('contextmenu', ev => ev.preventDefault());
sosBtn.addEventListener('click', () => { if (sosBtn.dataset.fired) { delete sosBtn.dataset.fired; return; } if (!S.sos.active) toast('緊急求救：請按住 SOS 連續 3 秒'); else showSos(); });
function openSosIntro() {
  openSheet(head('緊急求救 SOS') + `<div class="card"><p style="margin:0">發出求救後，系統會把你的<b>精確位置、所在建築與樓層、電量與狀況</b>傳送給附近 5 公里內所有黃金瞳用戶與救援志工，<b>不受隱身與屏蔽區限制</b>。</p></div>
    <p class="small">求救期間可使用：螢幕閃爍 SOS、警報聲、聲波信標、閃光燈（Android）、顯示定位碼讓救援者用鏡頭精準辨識你、一鍵撥打 119 與簡訊傳送位置。</p>
    <div class="lock">黃金瞳不能取代 119。若情況允許，請優先撥打 119（手機無 SIM 卡也可撥打 112）。</div>
    <button class="btn wide" style="background:#e53935;border-color:#e53935;color:#fff;min-height:56px;font-size:18px" id="sgo">立即發出求救</button>`, 'sos');
  $('#sgo').onclick = () => { GESonic.unlock(); startSOS(); };
}
function saveSos() { store.set('sosState', { active: S.sos.active, details: S.sos.details, since: S.sos.since, serverId: S.sos.serverId || null }); }
async function getBattery() { try { if (navigator.getBattery) { const b = await navigator.getBattery(); return Math.round(b.level * 100); } } catch {} return null; }
async function startSOS() {
  if (!EMBED) closeSheet(); else { sheet.classList.remove('open'); }
  postNative({ type: 'sos', active: true });
  if (!S.sos.active) { S.sos.active = true; S.sos.since = Date.now(); S.sos.acks = []; }
  saveSos(); showSos(); await wakeLock(true, S.sos);
  sendSOS(); clearInterval(sosTimer); sosTimer = setInterval(sendSOS, 15000);
}
async function sendSOS() {
  if (!S.sos.active) return;
  const lp = S.pos ? { lat: S.pos.lat, lon: S.pos.lon, acc: S.acc } : store.get('lastpos', null);
  if (!lp) { S.sos.net = '等待 GPS 定位中…'; renderSos(); return; }
  const battery = await getBattery();
  try {
    postNative({ type: 'sos_details', details: S.sos.details });
    const r = await api('sos_start', { lat: lp.lat, lon: lp.lon, acc: Math.round(lp.acc || 50), alt: S.alt, alt_acc: S.altAcc, battery, ...S.sos.details });
    S.sos.serverId = r.id; S.sos.view = r; S.sos.net = `已送出 · ${new Date().toLocaleTimeString('zh-TW', { hour: '2-digit', minute: '2-digit', second: '2-digit' })} · 附近在線 ${r.online_users} 人`;
    if (battery != null && battery < 20) { clearInterval(sosTimer); sosTimer = setInterval(sendSOS, 45000); } // 省電
    S.sos.offline = false;
  } catch (e) { S.sos.offline = true; S.sos.net = '網路中斷，將每 15 秒自動重試（' + e.message + '）'; }
  saveSos(); renderSos();
}
function sosText() {
  const lp = S.pos ? { lat: S.pos.lat, lon: S.pos.lon, acc: S.acc } : store.get('lastpos', null) || {};
  const v = S.sos.view || {}, dd = S.sos.details;
  const place = v.building ? `${v.building} ${v.floor_label || ''}` : (S.sync && S.sync.place ? `${S.sync.place.name} ${S.sync.place.floor_label || ''}` : '');
  return `【黃金瞳緊急求救】我需要協助！${place ? '位置：' + place + '。' : ''}座標 ${lp.lat?.toFixed(6)}, ${lp.lon?.toFixed(6)}（誤差約 ${Math.round(lp.acc || 0)} 公尺）https://maps.google.com/?q=${lp.lat?.toFixed(6)},${lp.lon?.toFixed(6)} ${dd.trapped ? '受困。' : ''}${dd.injured ? '有人受傷。' : ''}共 ${dd.people} 人。${dd.note || ''}`;
}
function showSos() { $('#sosov').hidden = false; renderSos(); }
function renderSos() {
  const ov = $('#sosov'); if (ov.hidden) return;
  const v = S.sos.view || {}, dd = S.sos.details, t = S.sos.tools, lp = S.pos ? { lat: S.pos.lat, lon: S.pos.lon, acc: S.acc } : store.get('lastpos', null);
  const acks = (v.acks || []).map(a => `<div class="ack"><b>${esc(a.name)}</b> ${({ received: '已收到你的求救', enroute: '正在前往', arrived: '已抵達現場', called119: '已幫你通報 119' })[a.status] || a.status}${a.msg ? '：' + esc(a.msg) : ''} <span>${ago(a.at)}</span></div>`).join('');
  $('#sosbody').innerHTML = `
    <div class="sos-top"><div class="sos-pulse"></div><div><div class="sos-title">求救中</div><div class="sos-net ${S.sos.offline ? 'bad' : ''}">${esc(S.sos.net || '傳送中…')}</div></div></div>
    <div class="sos-loc">${lp ? `${lp.lat.toFixed(6)}, ${lp.lon.toFixed(6)}　誤差 ±${Math.round(lp.acc || 0)}m` : '尚未取得位置'}${v.building ? `<br><b>${esc(v.building)} ${esc(v.floor_label || '樓層未知')}</b>` : ''}${S.alt != null ? `<br>GPS 高度 ${Math.round(S.alt)}m（±${Math.round(S.altAcc || 0)}m）` : ''}</div>
    ${acks ? `<div class="sos-acks"><b>救援回覆</b>${acks}</div>` : '<div class="sos-acks small2">尚無救援回覆。附近開啟 App 的用戶與救援志工會收到你的求救。</div>'}
    <div class="sos-grid">
      <a class="sbtn red" href="tel:119">撥打 119</a>
      <a class="sbtn" href="sms:${isIOS ? '&' : '?'}body=${encodeURIComponent(sosText())}">簡訊傳送位置</a>
      <button class="sbtn ${t.strobe ? 'on' : ''}" data-tool="strobe">螢幕閃爍 SOS</button>
      <button class="sbtn ${t.siren ? 'on' : ''}" data-tool="siren">警報聲</button>
      <button class="sbtn ${t.sonic ? 'on' : ''}" data-tool="sonic">聲波信標</button>
      <button class="sbtn ${t.torch ? 'on' : ''}" data-tool="torch">閃光燈</button>
      <button class="sbtn" data-tool="code">顯示定位碼</button>
      <button class="sbtn" data-tool="copy">複製位置文字</button>
    </div>
    <div class="sos-form">
      <div class="row"><span>人數</span>${[1, 2, 3, 5].map(n => `<button class="chip ${dd.people === n ? 'on' : ''}" data-pp="${n}">${n === 5 ? '5+' : n}</button>`).join('')}</div>
      <div class="row"><button class="chip ${dd.trapped ? 'on' : ''}" data-flag="trapped">受困</button><button class="chip ${dd.injured ? 'on' : ''}" data-flag="injured">有人受傷</button></div>
      <input class="in" id="snote" maxlength="200" placeholder="補充說明（例如：電梯旁、左腳受傷、聽得到外面聲音）" value="${esc(dd.note)}">
    </div>
    <div class="row" style="margin-top:14px"><button class="sbtn safe" id="ssafe">我已安全，解除求救</button><button class="sbtn ghost" id="scancel">誤觸取消</button><button class="sbtn ghost" id="shide">縮小</button></div>
    <p class="small2">黃金瞳不能取代 119。網頁版需要保持 App 在前景、螢幕開啟（已自動防止螢幕休眠）。</p>`;
  $$('[data-tool]', ov).forEach(b => b.onclick = () => sosTool(b.dataset.tool));
  $$('[data-pp]', ov).forEach(b => b.onclick = () => { dd.people = +b.dataset.pp; saveSos(); renderSos(); sendSOS(); });
  $$('[data-flag]', ov).forEach(b => b.onclick = () => { dd[b.dataset.flag] = dd[b.dataset.flag] ? 0 : 1; saveSos(); renderSos(); sendSOS(); });
  $('#snote').onchange = ev => { dd.note = ev.target.value.trim(); saveSos(); sendSOS(); };
  $('#ssafe').onclick = () => endSOS(true); $('#scancel').onclick = () => endSOS(false);
  $('#shide').onclick = () => { ov.hidden = true; if (EMBED) { postNative({ type: 'close' }); return; } toast('求救仍在進行中，點左下角 SOS 可回到求救畫面'); };
}
async function sosTool(k) {
  const t = S.sos.tools; GESonic.unlock();
  if (k === 'copy') { try { await navigator.clipboard.writeText(sosText()); toast('已複製位置文字，可貼到 LINE 或其他通訊軟體'); } catch { toast('無法複製，請長按畫面上的座標文字'); } return; }
  if (k === 'code') { openBeacon(); return; }
  t[k] = !t[k];
  if (k === 'siren') t.siren ? GESonic.startSiren() : GESonic.stopSiren();
  if (k === 'sonic') { if (t.sonic) { try { const c = await api('code_mine'); GESonic.startBeacon(c.sonic_id); } catch (e) { t.sonic = false; toast('無法取得聲波 ID：' + e.message); } } else GESonic.stopBeacon(); }
  if (k === 'strobe' || k === 'torch') {
    if (k === 'torch' && t.torch && !torchTrack()) { t.torch = false; toast('此手機瀏覽器不支援閃光燈控制（iPhone 網頁版不支援），請改用螢幕閃爍'); }
    runMorse();
  }
  renderSos();
}
function torchTrack() { const tr = camStream && camStream.getVideoTracks()[0]; const caps = tr && tr.getCapabilities ? tr.getCapabilities() : {}; return caps && caps.torch ? tr : null; }
function setTorch(on) { const tr = torchTrack(); if (tr) tr.applyConstraints({ advanced: [{ torch: on }] }).catch(() => {}); }
// 國際摩斯 SOS：··· ——— ···（點 250ms、劃 750ms）
const MORSE = [1, 1, 1, 3, 3, 3, 1, 1, 1];
function runMorse() {
  clearTimeout(strobeTimer); const st = $('#strobe'); const t = S.sos.tools;
  if (!t.strobe && !t.torch) { st.hidden = true; setTorch(false); return; }
  let i = 0;
  const step = () => {
    if (!t.strobe && !t.torch) { st.hidden = true; setTorch(false); return; }
    const k = i % (MORSE.length + 1);
    if (k === MORSE.length) { st.hidden = true; setTorch(false); i++; strobeTimer = setTimeout(step, 1750); return; }
    st.hidden = !t.strobe; if (t.torch) setTorch(true);
    strobeTimer = setTimeout(() => { st.hidden = true; setTorch(false); i++; strobeTimer = setTimeout(step, 250); }, MORSE[k] * 250);
  };
  step();
}
$('#strobe').onclick = () => { S.sos.tools.strobe = false; runMorse(); renderSos(); };
async function endSOS(safe) {
  try { await api('sos_cancel', { resolved: safe }); } catch (e) { toast('伺服器暫時無法連線，已在本機解除；恢復連線後請再確認'); }
  S.sos.active = false; S.sos.view = null; S.sos.serverId = null; const t = S.sos.tools; t.strobe = t.torch = false; runMorse();
  GESonic.stopSiren(); GESonic.stopBeacon(); clearInterval(sosTimer); sosTimer = null; saveSos(); wakeLock(false, S.sos);
  $('#sosov').hidden = true; toast(safe ? '已解除求救，很高興你平安' : '已取消求救');
  postNative({ type: 'sos', active: false });
  if (EMBED) setTimeout(() => postNative({ type: 'close' }), 1200);
}
// App 重新開啟時恢復進行中的求救


// ---------------- 救援：附近求救列表、方向引導、聲波搜尋 ----------------
async function openRescue() {
  openSheet(head('附近求救（5 公里）') + '<div id="rl">載入中…</div>', 'rescue');
  if (!S.pos) { $('#rl').textContent = '尚未取得 GPS 位置'; return; }
  try {
    const list = (await api('sos_list', { lat: S.pos.lat, lon: S.pos.lon })).filter(s => !s.mine);
    $('#rl').innerHTML = (S.me && !S.me.rescuer ? '<p class="small">提示：到「我的」開啟「救援志工模式」，有新求救時 App 會響鈴提醒。</p>' : '') +
      (list.length ? list.map(s => `<div class="card sos-card" data-sos="${s.id}"><div class="row" style="margin:0"><span class="arrow" data-br="${s.bearing}">➤</span><div style="flex:1"><b>${esc(s.nickname)}</b> <span class="small">${s.dist < 1000 ? Math.round(s.dist) + ' m' : (s.dist / 1000).toFixed(1) + ' km'}</span><div class="small">${s.building ? esc(s.building) + ' ' + esc(s.floor_label || '樓層未知') + ' · ' : ''}${s.trapped ? '受困 · ' : ''}${s.injured ? '受傷 · ' : ''}${s.people} 人${s.battery != null ? ' · 電量 ' + s.battery + '%' : ''} · ${s.stale ? '<b>最後訊號 ' + Math.round(s.age / 60) + ' 分鐘前</b>' : '持續求救中'}${s.acks.length ? ' · 已有 ' + s.acks.length + ' 則回覆' : ''}</div></div></div></div>`).join('') : '<p class="sub">附近 5 公里內目前沒有求救訊號。</p>') +
      `<button class="btn wide" id="lsn">聲波搜尋（尋找附近的警報聲與聲波信標）</button>`;
    $$('[data-sos]', body).forEach(x => x.onclick = () => openSosDetail(+x.dataset.sos));
    $('#lsn').onclick = () => openListen(null);
    rotateArrows();
  } catch (e) { $('#rl').textContent = e.message; }
}
function rotateArrows() { $$('.arrow', body).forEach(a => { const rel = angDiff(+a.dataset.br, camYaw()); a.style.transform = `rotate(${rel - 90}deg)`; }); }
setInterval(() => { if (sheetCtx === 'rescue' || sheetCtx === 'sosd') rotateArrows(); }, 300);
async function openSosDetail(id) {
  setNav('rescue');
  openSheet(head('求救詳情') + '<div id="sd">載入中…</div>', 'sosd');
  const load = async () => {
    if (!S.pos) return;
    const s = (await api('sos_list', { lat: S.pos.lat, lon: S.pos.lon })).find(x => x.id === id);
    if (!s) { $('#sd').innerHTML = '<p class="sub">這則求救已結束。</p>'; return; }
    $('.sh-h h3', body).textContent = '🆘 ' + s.nickname;
    $('#sd').innerHTML = `<div class="guide"><span class="arrow big" data-br="${s.bearing}">➤</span><div><div class="gd">${s.dist < 1000 ? Math.round(s.dist) + ' 公尺' : (s.dist / 1000).toFixed(2) + ' 公里'}</div><div class="small">方位 ${Math.round(s.bearing)}° · 對方定位誤差 ±${Math.round(s.acc)}m</div></div></div>
      <div class="card">${s.building ? `<b>${esc(s.building)} ${esc(s.floor_label || '樓層未知')}</b>${s.floor_src ? `（${s.floor_src === 'code' ? '掃描樓層碼，最準確' : s.floor_src === 'gps' ? 'GPS 高度推估' : '本人手動設定'}）` : ''}<br>` : ''}
        ${s.trapped ? '<b style="color:#e53935">受困</b> · ' : ''}${s.injured ? '<b style="color:#e53935">有人受傷</b> · ' : ''}${s.people} 人${s.battery != null ? ' · 電量 ' + s.battery + '%' : ''}<br>
        ${s.note ? '說明：' + esc(s.note) + '<br>' : ''}<span class="small">開始於 ${ago(s.created_at)} · 最後更新 ${ago(s.updated_at)}${s.stale ? '（訊號已中斷，以下為最後位置）' : ''}</span><br>
        <span class="small">座標 ${s.lat.toFixed(6)}, ${s.lon.toFixed(6)}</span> <a class="small" target="_blank" href="https://maps.google.com/?q=${s.lat},${s.lon}">在地圖開啟</a></div>
      <div class="row">${[['received', '已收到'], ['enroute', '我正前往'], ['arrived', '我已抵達'], ['called119', '已通報 119']].map(([k, t]) => `<button class="btn ${k === 'enroute' ? 'p' : ''}" data-ack="${k}">${t}</button>`).join('')}</div>
      <input class="in" id="ackm" maxlength="200" placeholder="給求救者的訊息（選填）：例如「我在一樓大廳，三分鐘到」">
      <button class="btn wide" id="lsn2">聲波搜尋（接近後尋找對方的警報聲與聲波信標）</button>
      <a class="btn wide" href="tel:119">撥打 119 通報</a>
      ${s.acks.length ? '<div class="card"><b>救援回覆紀錄</b>' + s.acks.map(a => `<div class="small">${esc(a.name)}：${({ received: '已收到', enroute: '正在前往', arrived: '已抵達', called119: '已通報 119' })[a.status]}${a.msg ? '－' + esc(a.msg) : ''}（${ago(a.at)}）</div>`).join('') + '</div>' : ''}`;
    $$('[data-ack]', body).forEach(b => b.onclick = async () => { try { await api('sos_ack', { sos_id: id, status: b.dataset.ack, msg: $('#ackm').value.trim() }); toast('已回覆求救者'); load(); } catch (e) { toast(e.message); } });
    $('#lsn2').onclick = () => openListen(s);
    rotateArrows();
  };
  try { await load(); } catch (e) { $('#sd').textContent = e.message; }
}
async function openListen(target) {
  openSheet(`<div class="sh-h"><button class="back" aria-label="返回">‹</button><h3>聲波搜尋</h3><button class="x" aria-label="關閉">×</button></div>
    <p class="small">保持安靜，慢慢移動手機。數值越大代表越接近。可聽見的警報聲能穿透牆壁與瓦礫；超高頻聲波信標只在數公尺內、無遮蔽時有效，但能辨識是誰。</p>
    <div class="card"><b>警報聲強度（2.9～3.3 kHz）</b><div class="meter"><i id="msir"></i></div><div class="small" id="tsir">—</div></div>
    <div class="card"><b>聲波信標強度（18～19.8 kHz）</b><div class="meter"><i id="mbea"></i></div><div class="small" id="tbea">—</div></div>
    <div class="card"><b>已辨識的信標</b><div id="lbea" class="small">尚未偵測到</div></div>`, 'listen');
  $('.back', body).onclick = () => { GESonic.stopListen(); target ? openSosDetail(target.id) : openRescue(); };
  $('.x', body).onclick = () => { GESonic.stopListen(); closeSheet(); };
  const found = new Map();
  const pct = db => Math.max(0, Math.min(100, (db + 100) * 1.4));
  try {
    await GESonic.startListen({
      onLevel: l => { const a = $('#msir'), b = $('#mbea'); if (!a) return GESonic.stopListen(); a.style.width = pct(l.sirenDb) + '%'; b.style.width = pct(l.beaconDb) + '%'; $('#tsir').textContent = l.sirenDb + ' dB'; $('#tbea').textContent = l.beaconDb + ' dB'; },
      onBeacon: async b => {
        let info = found.get(b.sid);
        if (!info) { try { info = (await api('code_resolve', { sonic: [b.sid] }))[0]; } catch { info = { found: false }; } }
        info.db = b.db; info.t = Date.now(); found.set(b.sid, info);
        try { navigator.vibrate && navigator.vibrate(60); } catch {}
        const el = $('#lbea'); if (!el) return;
        el.innerHTML = [...found.values()].sort((x, y) => y.db - x.db).map(x => `<div>${x.found ? '<b>' + esc(x.label) + '</b>' : '未知信標'} · ${x.db} dB · ${ago(x.t / 1000)}${target && x.ref === target.user_id ? ' <b style="color:#e53935">← 就是求救者</b>' : ''}</div>`).join('');
      },
    });
  } catch (e) { $('.card', body).insertAdjacentHTML('beforebegin', `<div class="lock">無法使用麥克風：${esc(e.message)}</div>`); }
}

// ================= 啟動流程 =================
if ('serviceWorker' in navigator && !EMBED) navigator.serviceWorker.register('sw.js').catch(() => {});
// 原生 App 提供位置（嵌入模式不自行定位）
window.GE_setPos = (lat, lon, acc, alt, altAcc, heading) => {
  S.pos = { lat, lon }; S.acc = acc || 30; S.alt = alt ?? null; S.altAcc = altAcc ?? null; S.lastFix = Date.now();
  if (heading != null) { S.heading = heading; S.oriOK = true; }
  store.set('lastpos', { lat, lon, acc: S.acc, alt: S.alt, t: Date.now() });
};
// 原生 App 關閉面板（下滑收起）時呼叫：安靜收起，不再通知原生
window.GE_hide = () => { sheet.classList.remove('open'); sheetCtx = null; clearInterval(chatPoll); chatPoll = null; try { GESonic.stopListen(); } catch {} };
window.GE_open = async (panel, data) => {
  if (data && data.me) S.me = data.me;
  if (!S.me) { try { S.me = await api('me'); } catch (e) { toast(e.message); return; } }
  if (data && data.entities) S.entities = data.entities;
  if (data && data.sync) S.sync = data.sync;
  if (data && data.native) S.native = data.native;
  if (data && data.me) S.me = data.me;
  if (data && typeof data.show_nearby === 'boolean') S.showNearby = data.show_nearby;
  const e = data && data.entity;
  if (e && !S.entities.find(x => x.id === e.id)) S.entities.push(e);
  ({ chats: openChats, shops: openShops, me: openMe, rescue: openRescue, zones: openZones, codes: openCodes, diag: openDiag, beacon: openBeacon,
     sos: () => (data && data.start ? startSOS() : S.sos.active ? showSos() : openSosIntro()), entity: () => openEntity(e.id), sosd: () => openSosDetail(data.id), friends: openFriends, building: () => openBuilding(data.id) })[panel]?.();
};
(async () => {
  if (EMBED) {
    document.body.classList.add('embed');
    if (HP.get('p') === 'auth') { store.del('token'); S.token = null; show('auth'); postNative({ type: 'ready' }); return; }
    if (HP.get('t')) { S.token = HP.get('t'); store.set('token', S.token); }
    // 預載模式：原生 App 啟動時先載入一次，之後開面板只呼叫 GE_open，不再重新下載網頁
    if (HP.get('p') === 'none') { show('ar'); $('#nocam').hidden = true; postNative({ type: 'ready' }); if (!S.me) api('me').then(m => { S.me = m; }).catch(() => {}); return; }
    const p = (HP.get('pos') || '').split(',').map(Number);
    if (p.length >= 2 && isFinite(p[0])) window.GE_setPos(p[0], p[1], p[2], p[3], p[4]);
    show('ar'); $('#nocam').hidden = true;
    let data = null; try { data = HP.get('d') ? JSON.parse(HP.get('d')) : null; } catch {}
    if (S.sos.active) { postNative({ type: 'sos', active: true }); showSos(); }
    else window.GE_open(HP.get('p') || 'me', data);
    postNative({ type: 'ready' });
    return;
  }
  if (!S.token) return show('auth');
  try { S.me = await api('me'); show('start'); } catch { show('auth'); }
})();
document.addEventListener('visibilitychange', () => { if (document.hidden) { /* 背景時不送位置；伺服器 25 秒後自動清除 */ clearInterval(syncTimer); syncTimer = null; } else if (running && !syncTimer) { syncTimer = setInterval(doSync, 2000); doSync(); } });
})();
