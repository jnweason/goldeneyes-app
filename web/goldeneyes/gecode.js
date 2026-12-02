/* GE-Code 黃金瞳定位碼 v1 — 自行開發的 2D 視覺信標（編碼器＋偵測器）
 *
 * 格式：8×8 模組
 *   ├ 外圈 1 模組黑框（偵測用）
 *   ├ 內部 6×6：四個角為方向標記（左上、右上、右下 = 黑；左下 = 白，可判斷 4 種旋轉）
 *   └ 其餘 32 格 = 24 bit ID + 8 bit CRC-8，再與固定遮罩 XOR（避免全黑 / 全白）
 *   外側需留至少 1 模組白邊（安靜區）
 *
 * 偵測流程：灰階 → Bradley 自適應門檻 → 連通元件 → 每列左右邊界求凸包
 *   → 凸包取四角 → 單應性（Homography）→ 每格多點取樣 → 黑框 / 白邊驗證
 *   → 4 種旋轉比對方向角 → 解遮罩 → CRC 檢查
 * 不依賴任何外部程式庫，可在瀏覽器與 Node.js 執行。 */
(function (root) {
'use strict';
const N = 8;                      // 模組數
const MASK = 0x5A3C96E1 >>> 0;    // 32 bit 遮罩
// 內部 6×6（座標 1..6）中，扣掉四個方向角後的資料格順序
const DATA_CELLS = [];
for (let r = 1; r <= 6; r++) for (let c = 1; c <= 6; c++) {
  const corner = (r === 1 || r === 6) && (c === 1 || c === 6);
  if (!corner) DATA_CELLS.push([r, c]);
}

function crc8(bytes) { // CRC-8/ATM (poly 0x07)
  let c = 0;
  for (const b of bytes) { c ^= b; for (let i = 0; i < 8; i++) c = (c & 0x80) ? ((c << 1) ^ 0x07) & 0xff : (c << 1) & 0xff; }
  return c;
}

/** 產生模組矩陣：1 = 黑，0 = 白（不含安靜區） */
function encode(id) {
  id = id >>> 0;
  if (id >= 1 << 24) throw new Error('GE-Code ID 必須小於 16777216');
  const crc = crc8([(id >> 16) & 255, (id >> 8) & 255, id & 255]);
  const word = ((((id << 8) | crc) >>> 0) ^ MASK) >>> 0;
  const m = Array.from({ length: N }, () => new Array(N).fill(0));
  for (let i = 0; i < N; i++) { m[0][i] = m[N - 1][i] = m[i][0] = m[i][N - 1] = 1; }
  m[1][1] = 1; m[1][6] = 1; m[6][6] = 1; m[6][1] = 0;
  DATA_CELLS.forEach(([r, c], k) => { m[r][c] = (word >>> (31 - k)) & 1; });
  return m;
}

/** 輸出 SVG 字串（quiet = 白邊模組數） */
function toSVG(id, opt = {}) {
  const quiet = opt.quiet ?? 1, size = opt.size ?? 240, m = encode(id), T = N + quiet * 2;
  let rects = '';
  for (let r = 0; r < N; r++) for (let c = 0; c < N; c++) if (m[r][c]) rects += `<rect x="${c + quiet}" y="${r + quiet}" width="1.02" height="1.02"/>`;
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${T} ${T}" width="${size}" height="${size}" shape-rendering="crispEdges"><rect width="${T}" height="${T}" fill="#fff"/><g fill="#000">${rects}</g></svg>`;
}

/** 在 2D canvas 上畫出 GE-Code */
function draw(ctx, id, x, y, size, quiet = 1) {
  const m = encode(id), T = N + quiet * 2, s = size / T;
  ctx.fillStyle = '#fff'; ctx.fillRect(x, y, size, size);
  ctx.fillStyle = '#000';
  for (let r = 0; r < N; r++) for (let c = 0; c < N; c++) if (m[r][c]) ctx.fillRect(Math.floor(x + (c + quiet) * s), Math.floor(y + (r + quiet) * s), Math.ceil(s), Math.ceil(s));
}

// ---------- 幾何工具 ----------
function homography(src, dst) { // 4 點對應，回傳 3x3（h33 = 1）
  const A = [], b = [];
  for (let i = 0; i < 4; i++) {
    const [x, y] = src[i], [u, v] = dst[i];
    A.push([x, y, 1, 0, 0, 0, -u * x, -u * y]); b.push(u);
    A.push([0, 0, 0, x, y, 1, -v * x, -v * y]); b.push(v);
  }
  for (let col = 0; col < 8; col++) { // 高斯消去（部分樞軸）
    let piv = col;
    for (let r = col + 1; r < 8; r++) if (Math.abs(A[r][col]) > Math.abs(A[piv][col])) piv = r;
    if (Math.abs(A[piv][col]) < 1e-12) return null;
    [A[col], A[piv]] = [A[piv], A[col]]; [b[col], b[piv]] = [b[piv], b[col]];
    for (let r = 0; r < 8; r++) if (r !== col) {
      const f = A[r][col] / A[col][col];
      for (let k = col; k < 8; k++) A[r][k] -= f * A[col][k];
      b[r] -= f * b[col];
    }
  }
  const h = b.map((v, i) => v / A[i][i]);
  return [h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7], 1];
}
function applyH(H, x, y) { const w = H[6] * x + H[7] * y + H[8]; return [(H[0] * x + H[1] * y + H[2]) / w, (H[3] * x + H[4] * y + H[5]) / w]; }
function cross(o, a, b) { return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0]); }
function convexHull(pts) {
  pts.sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  const lo = [], up = [];
  for (const p of pts) { while (lo.length >= 2 && cross(lo[lo.length - 2], lo[lo.length - 1], p) <= 0) lo.pop(); lo.push(p); }
  for (let i = pts.length - 1; i >= 0; i--) { const p = pts[i]; while (up.length >= 2 && cross(up[up.length - 2], up[up.length - 1], p) <= 0) up.pop(); up.push(p); }
  up.pop(); lo.pop(); return lo.concat(up);
}
function polyArea(p) { let a = 0; for (let i = 0; i < p.length; i++) { const q = p[(i + 1) % p.length]; a += p[i][0] * q[1] - q[0] * p[i][1]; } return Math.abs(a) / 2; }
const d2 = (a, b) => (a[0] - b[0]) ** 2 + (a[1] - b[1]) ** 2;
function quadFromHull(h) {
  if (h.length < 4) return null;
  let cx = 0, cy = 0; for (const p of h) { cx += p[0]; cy += p[1]; } cx /= h.length; cy /= h.length;
  let c1 = h[0]; for (const p of h) if (d2(p, [cx, cy]) > d2(c1, [cx, cy])) c1 = p;
  let c3 = h[0]; for (const p of h) if (d2(p, c1) > d2(c3, c1)) c3 = p;
  let c2 = null, c4 = null, m2 = 0, m4 = 0;
  for (const p of h) { const s = cross(c1, c3, p); if (s > m2) { m2 = s; c2 = p; } if (-s > m4) { m4 = -s; c4 = p; } }
  if (!c2 || !c4) return null;
  // 第二輪微調：以相鄰兩角連線再找一次，改善大透視時的角點
  let q = [c1, c2, c3, c4];
  for (let it = 0; it < 2; it++) {
    q = q.map((_, i) => {
      const prev = q[(i + 3) % 4], next = q[(i + 1) % 4];
      let best = q[i], bs = -Infinity;
      for (const p of h) { const s = -cross(prev, next, p); if (s > bs) { bs = s; best = p; } }
      return best;
    });
  }
  return q;
}

/** 偵測 GE-Code
 * @param gray Uint8Array 灰階影像；w,h 尺寸
 * @returns [{ id, corners:[[x,y]×4]（碼的左上、右上、右下、左下）, center:[x,y], size }] */
function detect(gray, w, h, opt = {}) {
  const minSide = opt.minSide ?? 10;
  // 1) 積分影像 + Bradley 自適應門檻
  const S = new Float64Array((w + 1) * (h + 1));
  for (let y = 0; y < h; y++) {
    let row = 0;
    for (let x = 0; x < w; x++) { row += gray[y * w + x]; S[(y + 1) * (w + 1) + x + 1] = S[y * (w + 1) + x + 1] + row; }
  }
  const r = Math.max(6, Math.round(Math.min(w, h) / 24)), T = opt.t ?? 0.12;
  const bin = new Uint8Array(w * h);
  for (let y = 0; y < h; y++) {
    const y0 = Math.max(0, y - r), y1 = Math.min(h - 1, y + r);
    for (let x = 0; x < w; x++) {
      const x0 = Math.max(0, x - r), x1 = Math.min(w - 1, x + r);
      const cnt = (x1 - x0 + 1) * (y1 - y0 + 1);
      const sum = S[(y1 + 1) * (w + 1) + x1 + 1] - S[y0 * (w + 1) + x1 + 1] - S[(y1 + 1) * (w + 1) + x0] + S[y0 * (w + 1) + x0];
      bin[y * w + x] = gray[y * w + x] * cnt < sum * (1 - T) ? 1 : 0;
    }
  }
  // 2) 連通元件（4 連通，堆疊式填充）
  const lab = new Int32Array(w * h), stack = new Int32Array(w * h);
  const results = [], seen = new Set();
  let nl = 0;
  for (let i0 = 0; i0 < w * h; i0++) {
    if (!bin[i0] || lab[i0]) continue;
    nl++; let sp = 0; stack[sp++] = i0; lab[i0] = nl;
    let count = 0, minx = w, maxx = 0, miny = h, maxy = 0;
    const rowMin = new Map(), rowMax = new Map();
    while (sp) {
      const i = stack[--sp], x = i % w, y = (i - x) / w; count++;
      if (x < minx) minx = x; if (x > maxx) maxx = x; if (y < miny) miny = y; if (y > maxy) maxy = y;
      const a = rowMin.get(y); if (a === undefined || x < a) rowMin.set(y, x);
      const b = rowMax.get(y); if (b === undefined || x > b) rowMax.set(y, x);
      if (x > 0 && bin[i - 1] && !lab[i - 1]) { lab[i - 1] = nl; stack[sp++] = i - 1; }
      if (x < w - 1 && bin[i + 1] && !lab[i + 1]) { lab[i + 1] = nl; stack[sp++] = i + 1; }
      if (y > 0 && bin[i - w] && !lab[i - w]) { lab[i - w] = nl; stack[sp++] = i - w; }
      if (y < h - 1 && bin[i + w] && !lab[i + w]) { lab[i + w] = nl; stack[sp++] = i + w; }
    }
    const bw = maxx - minx + 1, bh = maxy - miny + 1;
    if (bw < minSide || bh < minSide || count < 40 || bw > w * 0.95 || bh > h * 0.95) continue;
    const fill = count / (bw * bh);
    if (fill < 0.12 || fill > 0.97) continue;
    // 3) 凸包 → 四角
    const pts = [];
    for (const [yy, xx] of rowMin) { pts.push([xx, yy]); pts.push([rowMax.get(yy) + 1, yy]); }
    for (const [yy] of rowMin) { pts.push([rowMin.get(yy), yy + 1]); pts.push([rowMax.get(yy) + 1, yy + 1]); }
    const hull = convexHull(pts), q = quadFromHull(hull);
    if (!q) continue;
    const qa = polyArea(q), ha = polyArea(hull);
    if (qa < ha * 0.88) continue;
    const sides = [0, 1, 2, 3].map(k => Math.sqrt(d2(q[k], q[(k + 1) % 4])));
    if (Math.min(...sides) < minSide * 0.8 || Math.max(...sides) / Math.min(...sides) > 4) continue;
    // 讓四角依順時針排序
    if (cross(q[0], q[1], q[2]) < 0) q.reverse();
    const dec = decodeQuad(gray, w, h, q);
    if (dec && !seen.has(dec.id)) { seen.add(dec.id); results.push(dec); }
  }
  return results;
}

function sampleAt(gray, w, h, x, y) {
  if (x < 0 || y < 0 || x >= w - 1 || y >= h - 1) return -1;
  const x0 = Math.floor(x), y0 = Math.floor(y), fx = x - x0, fy = y - y0, i = y0 * w + x0;
  return gray[i] * (1 - fx) * (1 - fy) + gray[i + 1] * fx * (1 - fy) + gray[i + w] * (1 - fx) * fy + gray[i + w + 1] * fx * fy;
}

function decodeQuad(gray, w, h, q) {
  const H = homography([[0, 0], [N, 0], [N, N], [0, N]], q);
  if (!H) return null;
  const cell = (r, c) => { // 每格取 5 點平均
    let s = 0, n = 0;
    for (const [dx, dy] of [[0.5, 0.5], [0.3, 0.3], [0.7, 0.3], [0.3, 0.7], [0.7, 0.7]]) {
      const [x, y] = applyH(H, c + dx, r + dy); const v = sampleAt(gray, w, h, x, y);
      if (v >= 0) { s += v; n++; }
    }
    return n ? s / n : -1;
  };
  const v = Array.from({ length: N }, (_, r) => Array.from({ length: N }, (_, c) => cell(r, c)));
  // 黑框亮度與內部亮度範圍
  const border = [];
  for (let i = 0; i < N; i++) { border.push(v[0][i], v[N - 1][i]); if (i > 0 && i < N - 1) border.push(v[i][0], v[i][N - 1]); }
  if (border.some(x => x < 0)) return null;
  const inner = []; for (let r = 1; r < N - 1; r++) for (let c = 1; c < N - 1; c++) inner.push(v[r][c]);
  const black = border.slice().sort((a, b) => a - b)[Math.floor(border.length / 2)];
  const white = Math.max(...inner);
  // 安靜區（框外 0.5 模組）應為白
  const quiet = [];
  for (let i = 0; i < N; i++) for (const [r, c] of [[-0.5, i + 0.5], [N + 0.5, i + 0.5], [i + 0.5, -0.5], [i + 0.5, N + 0.5]]) {
    const [x, y] = applyH(H, c, r); const s = sampleAt(gray, w, h, x, y); if (s >= 0) quiet.push(s);
  }
  const qWhite = quiet.length ? quiet.slice().sort((a, b) => a - b)[Math.floor(quiet.length / 2)] : white;
  const hi = Math.max(white, qWhite);
  if (hi - black < 30) return null;
  const thr = (black + hi) / 2;
  if (border.filter(x => x < thr).length < border.length - 2) return null;
  if (quiet.length >= 8 && quiet.filter(x => x > thr).length < quiet.length * 0.7) return null;
  let bits = v.map(row => row.map(x => x < thr ? 1 : 0));
  for (let rot = 0; rot < 4; rot++) {
    if (bits[1][1] === 1 && bits[1][6] === 1 && bits[6][6] === 1 && bits[6][1] === 0) {
      let word = 0;
      DATA_CELLS.forEach(([r, c]) => { word = ((word << 1) | bits[r][c]) >>> 0; });
      word = (word ^ MASK) >>> 0;
      const id = word >>> 8, crc = word & 255;
      if (crc8([(id >> 16) & 255, (id >> 8) & 255, id & 255]) !== crc) return null;
      // 依旋轉調整角點，使 corners[0] 為碼的左上
      const corners = [0, 1, 2, 3].map(k => q[(k + 4 - rot) % 4]);
      const cx = corners.reduce((a, p) => a + p[0], 0) / 4, cy = corners.reduce((a, p) => a + p[1], 0) / 4;
      const size = [0, 1, 2, 3].reduce((a, k) => a + Math.sqrt(d2(corners[k], corners[(k + 1) % 4])), 0) / 4;
      return { id, corners, center: [cx, cy], size };
    }
    // 順時針旋轉位元矩陣 90°
    bits = bits[0].map((_, c) => bits.map(row => row[c]).reverse());
  }
  return null;
}

/** 由 RGBA 影像（canvas getImageData）轉灰階 */
function toGray(rgba, w, h, out) {
  const g = out || new Uint8Array(w * h);
  for (let i = 0, j = 0; i < w * h; i++, j += 4) g[i] = (rgba[j] * 77 + rgba[j + 1] * 150 + rgba[j + 2] * 29) >> 8;
  return g;
}

const api = { N, encode, toSVG, draw, detect, toGray, crc8, version: 1 };
if (typeof module !== 'undefined' && module.exports) module.exports = api; else root.GECode = api;
})(typeof self !== 'undefined' ? self : this);
