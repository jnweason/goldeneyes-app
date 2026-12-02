/* 黃金瞳 聲波信標 v1（自行開發）
 * 1) 超高頻 FSK 身分信標：18.0～19.5 kHz（多數成人幾乎聽不到），4 音 × 2 bit
 *    封包 = 掃頻前導音 19.3→19.8 kHz（抗房間回音造成的單頻抵消）300ms ＋ 16 個符號（每個 100ms）= 16 bit 聲波 ID ＋ 16 bit CRC-16，每 2.2 秒重複
 *    接收端需連續 2 次解出相同 ID 才確認（誤判率 < 1/65536）
 * 2) 可聞求救警報：2.9 / 3.3 kHz 交替，國際求救「三短聲」節奏（人耳最敏感的頻段）
 * 3) 接收端：Goertzel 濾波器組，前導偵測 → 符號判讀 → CRC 檢查，並輸出訊號強度（dB）供「越來越近」引導
 * 可在瀏覽器（WebAudio）與 Node.js（離線測試）執行。 */
(function (root) {
'use strict';
const PRE_F = 19500, PRE_MS = 300, SYM_MS = 100, GAP_MS = 300;
const PRE_LO = 19300, PRE_HI = 19800, PRE_SWEEP_MS = 50, PRE_BINS = [19350, 19475, 19600, 19725];
const TONES = [18000, 18375, 18750, 19125];
const NOISE_F = [16500, 17250, 20250];  // 背景雜訊參考頻率
const SIREN_F = [2900, 3300];

function crc16(bytes) { let c = 0xffff; for (const b of bytes) { c ^= b << 8; for (let i = 0; i < 8; i++) c = (c & 0x8000) ? ((c << 1) ^ 0x1021) & 0xffff : (c << 1) & 0xffff; } return c; }
function crc8(bytes) { let c = 0; for (const b of bytes) { c ^= b; for (let i = 0; i < 8; i++) c = (c & 0x80) ? ((c << 1) ^ 0x07) & 0xff : (c << 1) & 0xff; } return c; }
function toneInto(buf, off, n, f, sr, amp) {
  const ramp = Math.min(n >> 2, Math.round(sr * 0.006)); // 6ms 升降，避免爆音
  for (let i = 0; i < n; i++) {
    const e = i < ramp ? 0.5 - 0.5 * Math.cos(Math.PI * i / ramp) : i > n - ramp ? 0.5 - 0.5 * Math.cos(Math.PI * (n - i) / ramp) : 1;
    buf[off + i] += amp * e * Math.sin(2 * Math.PI * f * (off + i) / sr);
  }
}
/** 產生一個信標封包（Float32Array，含結尾靜音） */
function synth(sid, sr = 48000, amp = 0.9) {
  sid &= 0xffff;
  const bits = ((sid << 16) | crc16([sid >> 8, sid & 255])) >>> 0;
  const pre = Math.round(sr * PRE_MS / 1000), sym = Math.round(sr * SYM_MS / 1000), gap = Math.round(sr * GAP_MS / 1000);
  const buf = new Float32Array(pre + 16 * sym + gap);
  { // 掃頻前導：每 50ms 由 19.3 掃到 19.8 kHz（相位連續）
    const sw = Math.round(sr * PRE_SWEEP_MS / 1000), ramp = Math.round(sr * 0.006); let ph = 0;
    for (let i = 0; i < pre; i++) {
      const f = PRE_LO + (PRE_HI - PRE_LO) * ((i % sw) / sw); ph += 2 * Math.PI * f / sr;
      const e = i < ramp ? 0.5 - 0.5 * Math.cos(Math.PI * i / ramp) : i > pre - ramp ? 0.5 - 0.5 * Math.cos(Math.PI * (pre - i) / ramp) : 1;
      buf[i] += amp * e * Math.sin(ph);
    }
  }
  for (let k = 0; k < 16; k++) toneInto(buf, pre + k * sym, sym, TONES[(bits >>> (30 - 2 * k)) & 3], sr, amp);
  return buf;
}
/** 產生求救警報片段（約 2.2 秒：三短聲 + 停頓） */
function synthSiren(sr = 48000, amp = 0.95) {
  const n = Math.round(sr * 2.2), buf = new Float32Array(n), blast = Math.round(sr * 0.3), pause = Math.round(sr * 0.2);
  for (let b = 0; b < 3; b++) {
    const off = b * (blast + pause);
    for (let i = 0; i < blast; i++) { // 雙頻交替 + 方波泛音，聽感更刺耳易辨
      const f = (Math.floor(i / (sr * 0.05)) % 2) ? SIREN_F[1] : SIREN_F[0];
      const ph = 2 * Math.PI * f * i / sr;
      const e = Math.min(1, i / (sr * 0.01), (blast - i) / (sr * 0.01));
      buf[off + i] = amp * e * (0.8 * Math.sin(ph) + 0.2 * Math.sin(3 * ph));
    }
  }
  return buf;
}
function goertzel(x, start, n, f, sr) {
  const k = 2 * Math.cos(2 * Math.PI * f / sr); let s1 = 0, s2 = 0;
  for (let i = 0; i < n; i++) { const s = x[start + i] + k * s1 - s2; s2 = s1; s1 = s; }
  return (s1 * s1 + s2 * s2 - k * s1 * s2) / (n * n);
}

/** 接收器：持續餵入 PCM，回呼 onBeacon({sid, db}) 與 onLevel({beaconDb, sirenDb}) */
class Receiver {
  constructor(sr, cb = {}) {
    this.sr = sr; this.cb = cb;
    this.hop = Math.round(sr * 0.01);           // 10ms
    this.buf = new Float32Array(sr * 4); this.len = 0; this.pos = 0; this.base = 0; // base = 已捨棄的樣本數
    this.hist = [];                             // 每個 hop 的 {pe, nz, tn}
    this.inPre = 0; this.pending = null; this.cand = new Map(); this.lastLevel = 0;
    this.levels = { beacon: -120, siren: -120 };
  }
  push(chunk) {
    if (this.len + chunk.length > this.buf.length) {
      const keep = Math.round(this.sr * 2.5), from = this.len - keep;
      this.buf.copyWithin(0, from, this.len); this.len = keep; this.pos -= from; this.base += from;
      if (this.pending) this.pending.start -= from;
    }
    this.buf.set(chunk, this.len); this.len += chunk.length;
    this._scan();
  }
  _db(p) { return 10 * Math.log10(p + 1e-14); }
  _scan() {
    const { sr, hop } = this, sym = Math.round(sr * SYM_MS / 1000), W = 8;
    while (this.pos + hop <= this.len) {
      const x = this.buf, p = this.pos;
      const pe = PRE_BINS.reduce((a, f) => a + goertzel(x, p, hop, f, sr), 0) / 2;
      const nz = NOISE_F.reduce((a, f) => a + goertzel(x, p, hop, f, sr), 0) / NOISE_F.length;
      const tn = Math.max(...TONES.map(f => goertzel(x, p, hop, f, sr)));
      this.hist.push({ pe, nz, tn, p }); if (this.hist.length > 60) this.hist.shift();
      const win = this.hist.slice(-W);
      const sPe = win.reduce((a, h) => a + h.pe, 0), sNz = win.reduce((a, h) => a + h.nz, 0), sTn = win.reduce((a, h) => a + h.tn, 0);
      const pre = win.length === W && sPe > sNz * 4 && sPe > sTn * 2.5;
      const sir = goertzel(x, p, hop, SIREN_F[0], sr) + goertzel(x, p, hop, SIREN_F[1], sr);
      this.levels.siren = Math.max(this.levels.siren - 0.2, this._db(sir));
      if (pre) { this.inPre++; this.levels.beacon = Math.max(this.levels.beacon, this._db(sPe / W)); }
      else {
        if (this.inPre >= 12 && !this.pending) {
          // 找前導音真正結束的位置：往回找最後一個 pe 明顯大於雜訊的 hop
          const hs = this.hist; let endIdx = hs.length - 1;
          const ref = hs.slice(-W - 20).reduce((a, h) => Math.max(a, h.pe), 0);
          while (endIdx > 0 && hs[endIdx].pe < ref * 0.3) endIdx--;
          this.pending = { start: hs[endIdx].p + hop, db: this._db(sPe / W + ref) };
        }
        this.inPre = 0;
        this.levels.beacon -= 0.2;
      }
      if (this.pending && this.pending.start + 16 * sym + 3 * hop <= this.len) {
        const sid = this._decode(this.pending.start, sym);
        if (sid !== null) this._confirm(sid, this.pending.db);
        this.pending = null;
      }
      this.pos += hop;
      if (this.cb.onLevel && (this.pos + this.base - this.lastLevel) > sr * 0.1) { this.lastLevel = this.pos + this.base; this.cb.onLevel({ beaconDb: Math.round(this.levels.beacon), sirenDb: Math.round(this.levels.siren) }); }
    }
  }
  _confirm(sid, db) {
    const t = (this.pos + this.base) / this.sr, c = this.cand.get(sid);
    for (const [k, v] of this.cand) if (t - v.t > 8) this.cand.delete(k);
    if (c && t - c.t < 8) { this.cand.delete(sid); if (this.cb.onBeacon) this.cb.onBeacon({ sid, db: Math.round(db) }); }
    else this.cand.set(sid, { t });
  }
  _decode(start, sym) {
    const hop = this.hop; let best = null, bestQ = -1;
    for (let o = -9; o <= 4; o++) {
      let bits = 0, q = 0, ok = true;
      for (let k = 0; k < 16; k++) {
        const s = start + o * hop / 2 + k * sym + Math.round(sym * 0.3), n = Math.round(sym * 0.62);
        if (s < 0 || s + n > this.len) { ok = false; break; }
        const e = TONES.map(f => goertzel(this.buf, Math.round(s), n, f, this.sr));
        const sorted = e.slice().sort((a, b) => b - a);
        let bi = 0; for (let i = 1; i < 4; i++) if (e[i] > e[bi]) bi = i;
        q += Math.log10((sorted[0] + 1e-14) / (sorted[1] + 1e-14));
        bits = ((bits << 2) | bi) >>> 0;
      }
      if (!ok) continue;
      const sid = (bits >>> 16) & 0xffff;
      if (crc16([sid >> 8, sid & 255]) === (bits & 0xffff) && q > bestQ) { bestQ = q; best = sid; }
    }
    return best;
  }
}

// ---------- 瀏覽器端：播放與收音 ----------
let actx = null, txNode = null, sirenNode = null, rx = null;
function ctx() { if (!actx) actx = new (window.AudioContext || window.webkitAudioContext)(); if (actx.state === 'suspended') actx.resume(); return actx; }
function loop(buffer) { const c = ctx(), b = c.createBuffer(1, buffer.length, c.sampleRate); b.copyToChannel(buffer, 0); const s = c.createBufferSource(); s.buffer = b; s.loop = true; s.connect(c.destination); s.start(); return s; }
function startBeacon(sid) { stopBeacon(); const c = ctx(); txNode = loop(synth(sid, c.sampleRate, 0.9)); }
function stopBeacon() { if (txNode) { try { txNode.stop(); } catch {} txNode = null; } }
function startSiren() { stopSiren(); const c = ctx(); sirenNode = loop(synthSiren(c.sampleRate)); }
function stopSiren() { if (sirenNode) { try { sirenNode.stop(); } catch {} sirenNode = null; } }
async function startListen(cb) {
  stopListen();
  const c = ctx();
  const stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false } });
  const src = c.createMediaStreamSource(stream);
  const proc = c.createScriptProcessor(4096, 1, 1);
  const r = new Receiver(c.sampleRate, cb);
  proc.onaudioprocess = e => r.push(new Float32Array(e.inputBuffer.getChannelData(0)));
  const mute = c.createGain(); mute.gain.value = 0;
  src.connect(proc); proc.connect(mute); mute.connect(c.destination);
  rx = { stream, src, proc, mute };
  return c.sampleRate;
}
function stopListen() { if (rx) { try { rx.proc.disconnect(); rx.src.disconnect(); rx.stream.getTracks().forEach(t => t.stop()); } catch {} rx = null; } }

const api = { synth, synthSiren, Receiver, crc8, crc16, startBeacon, stopBeacon, startSiren, stopSiren, startListen, stopListen, unlock: () => ctx(), TONES };
if (typeof module !== 'undefined' && module.exports) module.exports = api; else root.GESonic = api;
})(typeof self !== 'undefined' ? self : this);
