// 黃金瞳 即時推播伺服器（Node.js，無外部套件）
// - App 以 WebSocket 連到 wss://主機/goldeneyes/ws?ticket=...（票證由 PHP 的 ws_ticket 簽發）
// - PHP 在位置更新、UWB 金鑰、訊息、好友邀請、求救時通知本伺服器（127.0.0.1:8090/notify）
// - 本伺服器只送出「叫醒」訊號 {t:'poke', why}，App 收到後立刻同步；所有資料與權限判斷仍在 PHP
'use strict';
const http = require('http');
const crypto = require('crypto');

const PORT = +(process.env.GE_PUSH_PORT || 8090);
const SECRET = process.env.GE_PUSH_SECRET || '';
const NEAR_M = 600;          // 這個距離內有人移動就叫醒
const SOS_M = 5000;
const MIN_GAP_MS = 250;      // 每個連線最多每 0.25 秒叫醒一次
if (!SECRET) { console.error('缺少 GE_PUSH_SECRET'); process.exit(1); }

const socks = new Map();     // uid → Set<client>
const pos = new Map();       // uid → {lat, lon, t}
let stats = { notify: 0, poke: 0 };

const b64u = b => Buffer.from(b).toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
function verify(ticket) {
  const [p, s] = String(ticket || '').split('.');
  if (!p || !s) return null;
  const exp = b64u(crypto.createHmac('sha256', SECRET).update(p).digest());
  if (exp.length !== s.length || !crypto.timingSafeEqual(Buffer.from(exp), Buffer.from(s))) return null;
  try {
    const o = JSON.parse(Buffer.from(p.replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString());
    return o.exp > Date.now() / 1000 ? o : null;
  } catch { return null; }
}
function dist(a, b) {
  const R = 6371008.8, r = Math.PI / 180, dp = (b.lat - a.lat) * r, dl = (b.lon - a.lon) * r;
  const h = Math.sin(dp / 2) ** 2 + Math.cos(a.lat * r) * Math.cos(b.lat * r) * Math.sin(dl / 2) ** 2;
  return 2 * R * Math.asin(Math.min(1, Math.sqrt(h)));
}
function frame(str) {
  const p = Buffer.from(str); const n = p.length;
  const h = n < 126 ? Buffer.from([0x81, n]) : Buffer.from([0x81, 126, n >> 8, n & 255]);
  return Buffer.concat([h, p]);
}
function send(c, obj) { if (!c.dead) try { c.sock.write(frame(JSON.stringify(obj))); } catch { c.dead = true; } }
function poke(uid, why) {
  const set = socks.get(uid); if (!set) return;
  for (const c of set) {
    const now = Date.now();
    c.why.add(why);
    if (c.timer) continue;
    const wait = Math.max(0, c.last + MIN_GAP_MS - now);
    c.timer = setTimeout(() => { c.timer = null; c.last = Date.now(); stats.poke++; send(c, { t: 'poke', why: [...c.why] }); c.why.clear(); }, wait);
  }
}
function around(p, radius, except, why) {
  for (const [uid] of socks) {
    if (uid === except) continue;
    const q = pos.get(uid);
    if (q && dist(p, q) <= radius) poke(uid, why);
  }
}
function handle(ev) {
  stats.notify++;
  const uid = +ev.uid;
  if (ev.t === 'pos' && isFinite(ev.lat) && isFinite(ev.lon)) {
    const p = { lat: +ev.lat, lon: +ev.lon, t: Date.now() };
    const old = pos.get(uid); pos.set(uid, p);
    around(p, NEAR_M, uid, 'near');
    if (old && dist(old, p) > 50) around(old, NEAR_M, uid, 'near');   // 離開舊位置附近的人也要更新
  } else if (ev.t === 'gone') {
    const old = pos.get(uid); pos.delete(uid);
    if (old) around(old, NEAR_M, uid, 'near');
  } else if (ev.t === 'poke') poke(uid, String(ev.why || 'sync'));
  else if (ev.t === 'sos' && isFinite(ev.lat)) around({ lat: +ev.lat, lon: +ev.lon }, SOS_M, uid, 'sos');
}

// ── App 之間的即時中繼（聲波測距協調、移動狀態），不經過 PHP，延遲只有網路單程 ──
const RELAY_M = 3000;        // 只允許 3 km 內的用戶互相中繼（防濫用）
const MV_M = 200;            // 移動狀態只送給 200 m 內的人
function nearEnough(a, b, m) { const p = pos.get(a), q = pos.get(b); return !p || !q || dist(p, q) <= m; }
function onClient(c, m) {
  if (!m || typeof m !== 'object') return;
  const now = Date.now();
  c.rate = (c.rate || 0) * Math.exp(-(now - (c.rateT || now)) / 1000) + 1; c.rateT = now;
  if (c.rate > 40) return;                                   // 每秒最多約 40 則
  if (m.t === 'ping') return send(c, { t: 'pong', ts: m.ts });
  if (m.t === 'relay' && Number.isInteger(m.to) && m.to !== c.uid && m.data && JSON.stringify(m.data).length < 2000) {
    if (!nearEnough(c.uid, m.to, RELAY_M)) return;
    const set = socks.get(m.to); if (!set) return send(c, { t: 'relay_fail', to: m.to, data: m.data });
    stats.relay = (stats.relay || 0) + 1;
    for (const x of set) send(x, { t: 'relay', from: c.uid, data: m.data });
    return;
  }
  if (m.t === 'mv') {
    const p = pos.get(c.uid); if (!p) return;
    const msg = { t: 'mv', from: c.uid, sp: +m.sp || 0, st: +m.st || 0 };
    if (typeof m.c === 'string' && m.c.length <= 40) msg.c = m.c;   // 狀態：版本、麥克風、附近互動、雷達畫面
    for (const [uid, set] of socks) {
      if (uid === c.uid) continue;
      const q = pos.get(uid); if (!q || dist(p, q) > MV_M) continue;
      for (const x of set) send(x, msg);
    }
  }
}

const server = http.createServer((req, res) => {
  if (req.method === 'POST' && req.url === '/notify') {
    if (req.headers['x-secret'] !== SECRET) { res.writeHead(403); return res.end(); }
    let body = '';
    req.on('data', d => { body += d; if (body.length > 1e6) req.destroy(); });
    req.on('end', () => {
      try { const j = JSON.parse(body); (Array.isArray(j) ? j : [j]).forEach(handle); } catch {}
      res.writeHead(204); res.end();
    });
    return;
  }
  if (req.url === '/status') {
    let n = 0; for (const s of socks.values()) n += s.size;
    res.writeHead(200, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify({ ok: true, connections: n, users: socks.size, positions: pos.size, ...stats, uptime: Math.round(process.uptime()) }));
  }
  res.writeHead(404); res.end();
});

server.on('upgrade', (req, sock) => {
  const u = new URL(req.url, 'http://x');
  const who = u.pathname === '/ws' && verify(u.searchParams.get('ticket'));
  const key = req.headers['sec-websocket-key'];
  if (!who || !key) { sock.end('HTTP/1.1 401 Unauthorized\r\n\r\n'); return; }
  const accept = crypto.createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
  sock.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + accept + '\r\n\r\n');
  sock.setNoDelay(true);
  const c = { sock, uid: who.uid, last: 0, timer: null, why: new Set(), alive: Date.now(), dead: false };
  if (!socks.has(c.uid)) socks.set(c.uid, new Set());
  socks.get(c.uid).add(c);
  send(c, { t: 'hello', uid: c.uid });
  let buf = Buffer.alloc(0);
  sock.on('data', d => {
    c.alive = Date.now();
    buf = Buffer.concat([buf, d]);
    while (buf.length >= 2) {
      const op = buf[0] & 15, masked = buf[1] & 128; let len = buf[1] & 127, off = 2;
      if (len === 126) { if (buf.length < 4) return; len = buf.readUInt16BE(2); off = 4; }
      else if (len === 127) { if (buf.length < 10) return; len = Number(buf.readBigUInt64BE(2)); off = 10; }
      if (len > 65536) { sock.destroy(); return; }
      const need = off + (masked ? 4 : 0) + len;
      if (buf.length < need) return;
      let data = buf.subarray(off + (masked ? 4 : 0), need);
      if (masked) { const m = buf.subarray(off, off + 4); data = Buffer.from(data.map((b, i) => b ^ m[i % 4])); }
      buf = buf.subarray(need);
      if (op === 8) { sock.end(Buffer.from([0x88, 0])); return; }
      if (op === 9) { const h = Buffer.from([0x8A, data.length]); try { sock.write(Buffer.concat([h, data])); } catch {} }
      if (op === 1) { try { onClient(c, JSON.parse(data.toString())); } catch {} }
    }
  });
  const drop = () => { c.dead = true; clearTimeout(c.timer); const s = socks.get(c.uid); if (s) { s.delete(c); if (!s.size) socks.delete(c.uid); } };
  sock.on('close', drop); sock.on('error', drop);
});

// 心跳：每 25 秒 ping，90 秒沒有回應就斷線；清除 2 分鐘未更新的位置
setInterval(() => {
  const now = Date.now();
  for (const set of socks.values()) for (const c of set) {
    if (now - c.alive > 90000) { try { c.sock.destroy(); } catch {} continue; }
    try { c.sock.write(Buffer.from([0x89, 0])); } catch {}
  }
  for (const [uid, p] of pos) if (now - p.t > 120000) pos.delete(uid);
}, 25000);

server.listen(PORT, '127.0.0.1', () => console.log('黃金瞳推播伺服器啟動於 127.0.0.1:' + PORT));
