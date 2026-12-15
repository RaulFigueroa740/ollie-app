// A 3D head built from one photo (MediaPipe face mesh + a relief for hair/neck), with a small facial rig:
// jaw, lip width/round, smile, upper lip, blinks (per eye), wide eyes, brows, gaze. Shared by the talking head
// page (photo texture) and Ollie's welcome screen (grey clay / hologram).
import * as THREE from "./lib/three.module.min.js";

const S = 0.01;                    // pixels -> world units
const ss = (a, b, x) => { const t = Math.min(1, Math.max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t); };
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x));

const INNER_UP = [191, 80, 81, 82, 13, 312, 311, 310, 415];
const INNER_LO = [95, 88, 178, 87, 14, 317, 402, 318, 324];
const OUTER_UP = [185, 40, 39, 37, 0, 267, 269, 270, 409];
const OUTER_LO = [146, 91, 181, 84, 17, 314, 405, 321, 375];
const EYES = [ // image-left eye, image-right eye
  { up: [33, 246, 161, 160, 159, 158, 157, 173, 133], lo: [33, 7, 163, 144, 145, 153, 154, 155, 133] },
  { up: [362, 398, 384, 385, 386, 387, 388, 466, 263], lo: [362, 382, 381, 380, 374, 373, 390, 249, 263] },
];

function curve(pts) { // y(x) through points, sorted by x, flat beyond ends
  const p = pts.slice().sort((a, b) => a[0] - b[0]);
  return x => {
    if (x <= p[0][0]) return p[0][1];
    for (let i = 1; i < p.length; i++) if (x <= p[i][0]) {
      const t = (x - p[i - 1][0]) / (p[i][0] - p[i - 1][0] || 1); return p[i - 1][1] + t * (p[i][1] - p[i - 1][1]);
    }
    return p[p.length - 1][1];
  };
}

export async function loadHeadData(base = ".") {
  return (await fetch(`${base}/mesh.json`)).json();
}

/** Build the head. opts.texture: THREE.Texture (photo) or null for grey; opts.material overrides. Returns {group, rig, update}. */
export function createHead(data, opts = {}) {
  const V = data.verts, nF = data.nFace, W = data.w, H = data.h;
  const L = i => V[i];
  const cx = (L(234)[0] + L(454)[0]) / 2, cy = L(168)[1];
  const camD = opts.cameraDistance ?? 2300; // px; used to undo perspective so the front view matches the photo

  // --- geometry -----------------------------------------------------------------------------------------------
  const n = V.length;
  const base = new Float32Array(n * 3), pos = new Float32Array(n * 3), uv = new Float32Array(n * 2), uvBase = new Float32Array(n * 2);
  const toWorld = (x, y, z, out, k) => {
    const f = (camD - z) / camD;
    out[k] = (x - cx) * f * S; out[k + 1] = -(y - cy) * f * S; out[k + 2] = z * S;
  };
  for (let i = 0; i < n; i++) {
    toWorld(V[i][0], V[i][1], V[i][2], base, i * 3);
    uv[i * 2] = uvBase[i * 2] = V[i][0] / W; uv[i * 2 + 1] = uvBase[i * 2 + 1] = 1 - V[i][1] / H;
  }
  pos.set(base);
  const tris = [...data.faceTris, ...data.eyeTris, ...data.outerTris];
  const index = [];
  for (const [a, b, c] of tris) { // wind every triangle to face the camera
    const area = (V[b][0] - V[a][0]) * (V[a][1] - V[c][1]) - (V[a][1] - V[b][1]) * (V[c][0] - V[a][0]);
    area > 0 ? index.push(a, b, c) : index.push(a, c, b);
  }
  const geo = new THREE.BufferGeometry();
  geo.setAttribute("position", new THREE.BufferAttribute(pos, 3));
  geo.setAttribute("uv", new THREE.BufferAttribute(uv, 2));
  geo.setIndex(index);
  geo.computeVertexNormals();

  // --- rig weights (all in photo pixels) ----------------------------------------------------------------------
  const mc = [(L(13)[0] + L(14)[0]) / 2, (L(13)[1] + L(14)[1]) / 2];
  const mhw = Math.abs(L(291)[0] - L(61)[0]) / 2;
  const dChin = L(152)[1] - mc[1];
  const lipLine = curve([L(61), L(78), L(13), L(308), L(291)].map(p => [p[0], p[1]]).concat([[L(14)[0], (L(13)[1] + L(14)[1]) / 2]]));
  const inUp = new Set(INNER_UP), inLo = new Set(INNER_LO);
  const isFaceOval = new Set(data.groups.oval);
  const jaw = new Float32Array(n), lip = new Float32Array(n), upLip = new Float32Array(n), corner = new Float32Array(n),
        cheek = new Float32Array(n), brow = new Float32Array(n);
  const browPts = [...data.groups.leftBrow, ...data.groups.rightBrow].map(L);
  const cornerL = L(61), cornerR = L(291), cheekL = L(205), cheekR = L(425);
  const g2 = (p, q, r) => Math.exp(-((p[0] - q[0]) ** 2 + (p[1] - q[1]) ** 2) / (2 * r * r));

  for (let i = 0; i < nF; i++) {
    const [x, y] = V[i];
    const ax = Math.abs(x - mc[0]) / mhw, dy = y - lipLine(x);
    let w = ss(-2, 8 + 22 * clamp(ax - 0.7, 0, 2), dy) * (1 - ss(2.3, 3.6, ax));
    if (inLo.has(i)) w = 1; else if (inUp.has(i)) w = 0;
    if (i === 78 || i === 308) w = 0.45;
    if (i === 61 || i === 291) w = 0.3;
    jaw[i] = w;
    lip[i] = Math.exp(-(((x - mc[0]) / (mhw * 1.35)) ** 2 + ((y - mc[1]) / (dChin * 0.42)) ** 2) / 2);
    upLip[i] = inUp.has(i) ? 1 : OUTER_UP.includes(i) ? 0.55 : (dy < 0 ? Math.exp(-((dy / 14) ** 2)) * lip[i] * 0.6 : 0);
    corner[i] = Math.max(g2(V[i], cornerL, 17), g2(V[i], cornerR, 17));
    cheek[i] = Math.max(g2(V[i], cheekL, 38), g2(V[i], cheekR, 38));
    let bd = 1e9, by = 0; for (const p of browPts) { const d = Math.hypot(p[0] - x, p[1] - y); if (d < bd) { bd = d; by = p[1]; } }
    brow[i] = Math.exp(-(bd * bd) / (2 * 16 * 16)) + (y < by ? 0.55 * Math.exp(-(((by - y) / 70) ** 2)) : 0);
  }
  // hair/neck verts: follow the nearest face-edge vertex a little (so the jaw doesn't tear from the neck)
  const ovalIdx = data.groups.oval;
  for (let i = nF; i < n; i++) {
    const [x, y] = V[i]; let bd = 1e9, bj = 0, bb = 0;
    for (const j of ovalIdx) { const d = Math.hypot(V[j][0] - x, V[j][1] - y); if (d < bd) { bd = d; bj = jaw[j]; bb = brow[j]; } }
    jaw[i] = y > lipLine(x) ? bj * (1 - ss(0, 55, bd)) : 0;
    brow[i] = bb * (1 - ss(0, 40, bd)) * 0.5;
  }
  for (const i of ovalIdx) brow[i] *= 0.6;

  // eyes: upper/lower lid curves; collapse toward the lower lid to blink.
  const eyeRig = EYES.map(e => {
    const up = curve(e.up.map(i => [L(i)[0], L(i)[1]])), lo = curve(e.lo.map(i => [L(i)[0], L(i)[1]]));
    const x0 = L(e.up[0])[0], x1 = L(e.up[e.up.length - 1])[0];
    const xs = [Math.min(x0, x1), Math.max(x0, x1)];
    const lowSet = new Set(e.lo), w = new Float32Array(n), skin = new Float32Array(n);
    for (let i = 0; i < nF; i++) {
      const [x, y] = V[i];
      if (x < xs[0] - 4 || x > xs[1] + 4) continue;
      const hx = 1 - ss((xs[1] - xs[0]) * 0.42, (xs[1] - xs[0]) * 0.58, Math.abs(x - (xs[0] + xs[1]) / 2));
      if (lowSet.has(i)) continue;
      const u = up(x), l = lo(x);
      if (y >= u - 0.5 && y <= l + 0.5) w[i] = 1;                              // the eye itself, upper lid, iris
      else if (y < u) skin[i] = (1 - ss(0, 30, u - y)) * hx;                    // lid skin above follows
    }
    return { up, lo, w, skin };
  });
  const irisIdx = []; for (let i = 468; i < Math.min(478, nF); i++) irisIdx.push(i);

  // --- material + mesh ---------------------------------------------------------------------------------------
  const mat = opts.material ?? new THREE.MeshStandardMaterial({
    map: opts.texture ?? null, color: opts.texture ? 0xffffff : 0x9a9ea6, roughness: 0.62, metalness: 0.0,
    side: THREE.DoubleSide, alphaTest: opts.texture ? 0.5 : 0, transparent: false,
  });
  if (opts.texture && !opts.material) { mat.emissiveMap = opts.texture; mat.emissive = new THREE.Color(0xffffff); mat.emissiveIntensity = 0.3; }
  const mesh = new THREE.Mesh(geo, mat);

  // mouth interior (drawn first, no depth write: only seen through the mouth opening)
  const mouthW = mhw * 2.3 * S, mouthH = dChin * 0.9 * S;
  const mkCanvas = (draw) => { const c = document.createElement("canvas"); c.width = 256; c.height = 192; draw(c.getContext("2d")); const t = new THREE.CanvasTexture(c); t.colorSpace = THREE.SRGBColorSpace; return t; };
  const teeth = (ctx, top, h) => {
    // one band of teeth: soft vertical shading, darker toward the mouth corners, faint gaps, shadow under the lip
    const x0 = 46, x1 = 210;
    const g = ctx.createLinearGradient(0, top, 0, top + h); g.addColorStop(0, "#ebe6dc"); g.addColorStop(1, "#b9b1a4");
    ctx.fillStyle = g; ctx.beginPath(); ctx.roundRect(x0, top, x1 - x0, h, [0, 0, 7, 7]); ctx.fill();
    const widths = [14, 15, 17, 22, 22, 17, 15, 14]; let x = 128 - widths.reduce((p, q) => p + q, 0) / 2;
    ctx.strokeStyle = "rgba(110,95,80,.28)"; ctx.lineWidth = 1.2;
    for (let k = 0; k < widths.length - 1; k++) { x += widths[k]; ctx.beginPath(); ctx.moveTo(x, top + 3); ctx.lineTo(x, top + h); ctx.stroke(); }
    const side = ctx.createLinearGradient(x0, 0, x1, 0);
    side.addColorStop(0, "rgba(20,6,8,.85)"); side.addColorStop(0.28, "rgba(20,6,8,0)"); side.addColorStop(0.72, "rgba(20,6,8,0)"); side.addColorStop(1, "rgba(20,6,8,.85)");
    ctx.fillStyle = side; ctx.fillRect(x0, top, x1 - x0, h);
    const sh = ctx.createLinearGradient(0, top, 0, top + 7); sh.addColorStop(0, "rgba(30,10,12,.55)"); sh.addColorStop(1, "rgba(30,10,12,0)");
    ctx.fillStyle = sh; ctx.fillRect(x0, top, x1 - x0, 7);
  };
  const tint = opts.texture ? null : "#6d7179";
  const upperTex = mkCanvas(ctx => {
    const g = ctx.createRadialGradient(128, 70, 10, 128, 80, 150); g.addColorStop(0, tint ?? "#3a0d12"); g.addColorStop(1, tint ? "#2b2e33" : "#0d0305");
    ctx.fillStyle = g; ctx.fillRect(0, 0, 256, 192); teeth(ctx, 0, 28);
  });
  const lowerTex = mkCanvas(ctx => {
    ctx.clearRect(0, 0, 256, 192);
    ctx.fillStyle = tint ? "#55595f" : "#7c2a33"; ctx.beginPath(); ctx.ellipse(128, 120, 78, 46, 0, 0, Math.PI * 2); ctx.fill();
    teeth(ctx, 16, 18);
  });
  const quad = (tex, order) => {
    const m = new THREE.Mesh(new THREE.PlaneGeometry(mouthW, mouthH),
      new THREE.MeshBasicMaterial({ map: tex, transparent: false, alphaTest: 0.5, depthWrite: false, depthTest: false }));
    m.renderOrder = order; return m;
  };
  const mouthZ = (L(13)[2] - 18) * S;
  const upperQ = quad(upperTex, -2), lowerQ = quad(lowerTex, -1);
  const mTop = -(L(13)[1] - cy) * S;
  upperQ.position.set((mc[0] - cx) * S, mTop - mouthH / 2 + 0.02, mouthZ);
  lowerQ.position.set((mc[0] - cx) * S, -(L(14)[1] - cy) * S - mouthH / 2 + 0.1, mouthZ + 0.01);
  const lowerY0 = lowerQ.position.y;

  const head = new THREE.Group(); head.add(upperQ, lowerQ, mesh);
  // pivot: rotate around the middle of the skull, not the photo plane
  const pivot = new THREE.Group(); const pz = -110 * S, py = -(L(6)[1] - cy) * S;
  head.position.set(0, -py, -pz); pivot.position.set(0, py, pz); pivot.add(head);
  const group = new THREE.Group(); group.add(pivot);

  // --- per-frame rig ----------------------------------------------------------------------------------------
  const rig = { jaw: 0, wide: 0, smile: 0, upper: 0, blinkL: 0, blinkR: 0, eyesWide: 0, brows: 0, gazeX: 0, gazeY: 0, yaw: 0, pitch: 0, roll: 0 };
  const openPx = dChin * 0.3;
  function update() {
    const r = rig;
    for (let i = 0; i < n; i++) {
      const [x, y, z] = V[i];
      let dx = 0, dy = 0, dz = 0;
      if (jaw[i]) { dy += r.jaw * jaw[i] * openPx; dz -= r.jaw * jaw[i] * openPx * 0.35; }
      if (lip[i] && r.wide) { dx += r.wide * lip[i] * ((x - mc[0]) / mhw) * 7; if (r.wide < 0) dz += -r.wide * lip[i] * 9; }
      if (upLip[i] && r.upper) dy -= r.upper * upLip[i] * 3.5;
      if (corner[i] && r.smile) { dy -= r.smile * corner[i] * 8; dx += r.smile * corner[i] * Math.sign(x - mc[0]) * 5; }
      if (cheek[i] && r.smile) dy -= r.smile * cheek[i] * 3.5;
      if (brow[i] && r.brows) dy -= r.brows * brow[i] * 11;
      for (let e = 0; e < 2; e++) {
        const er = eyeRig[e], b = e === 0 ? r.blinkL : r.blinkR;
        if (er.w[i] || er.skin[i]) {
          const u = er.up(x), l = er.lo(x);
          if (er.w[i]) dy += b * 0.94 * (l - y) - r.eyesWide * 3 * (1 - b) * (1 - (y - u) / Math.max(1, l - u));
          else { dy += b * 0.94 * (l - u) * er.skin[i]; dy -= r.eyesWide * 3 * er.skin[i]; }
        }
      }
      const f = (camD - (z + dz)) / camD;
      pos[i * 3] = (x + dx - cx) * f * S; pos[i * 3 + 1] = -(y + dy - cy) * f * S; pos[i * 3 + 2] = (z + dz) * S;
    }
    for (const i of irisIdx) { uv[i * 2] = uvBase[i * 2] - r.gazeX * 3.5 / W; uv[i * 2 + 1] = uvBase[i * 2 + 1] + r.gazeY * 2 / H; }
    geo.attributes.position.needsUpdate = true; geo.attributes.uv.needsUpdate = true;
    geo.computeVertexNormals();
    lowerQ.position.y = lowerY0 - r.jaw * openPx * 0.95 * S;
    pivot.rotation.set(r.pitch, r.yaw, r.roll, "YXZ");
  }
  update();
  return { group, mesh, rig, update, size: { w: W * S, h: H * S }, faceCenterY: py };
}

/** Lifelike idle motion + speech-driven mouth on top of a rig. Call tick(dt, speech) every frame. */
export function createAnimator(rig) {
  let t = 0, nextBlink = 1.5, blinkT = -1, doubleBlink = false, sacT = 0, gx = 0, gy = 0;
  const sm = { jaw: 0, wide: 0, upper: 0, brows: 0, nod: 0 };
  const expr = { smile: 0, brows: 0, eyesWide: 0, jaw: 0, wink: 0 };
  const exprTarget = { smile: 0, brows: 0, eyesWide: 0, jaw: 0, wink: 0 };
  let exprUntil = 0;
  const api = {
    look: { x: 0, y: 0 },          // -1..1 where to look (e.g. the pointer)
    headFollow: 1,
    express(name, secs = 1.8) {
      Object.keys(exprTarget).forEach(k => exprTarget[k] = 0);
      if (name === "smile") exprTarget.smile = 1;
      if (name === "surprised") { exprTarget.brows = 1; exprTarget.eyesWide = 1; exprTarget.jaw = 0.45; }
      if (name === "wink") exprTarget.wink = 1, exprTarget.smile = 0.6, secs = 0.7;
      if (name === "blink") blinkT = 0;
      exprUntil = t + secs;
    },
    tick(dt, sp) {
      t += dt;
      if (t > exprUntil) Object.keys(exprTarget).forEach(k => exprTarget[k] = 0);
      for (const k in expr) expr[k] += (exprTarget[k] - expr[k]) * (1 - Math.exp(-dt * 9));
      // speech: open = loudness, wide/round = brightness
      const target = sp ? sp : { open: 0, bright: 0, emph: 0 };
      const att = target.open > sm.jaw ? 28 : 14;
      sm.jaw += (target.open - sm.jaw) * (1 - Math.exp(-dt * att));
      sm.wide += ((target.open > 0.05 ? target.bright : 0) - sm.wide) * (1 - Math.exp(-dt * 12));
      sm.upper += (target.open * 0.8 - sm.upper) * (1 - Math.exp(-dt * 16));
      sm.brows += (target.emph - sm.brows) * (1 - Math.exp(-dt * (target.emph > sm.brows ? 10 : 3)));
      sm.nod += (target.emph * 0.6 - sm.nod) * (1 - Math.exp(-dt * 6));
      // blinks every 2-5 s, sometimes double
      if (t > nextBlink && blinkT < 0) { blinkT = 0; doubleBlink = Math.random() < 0.18; nextBlink = t + 2 + Math.random() * 3.2; }
      let blink = 0;
      if (blinkT >= 0) {
        blinkT += dt; const d = 0.17;
        blink = blinkT < d ? Math.sin(Math.PI * blinkT / d) : 0;
        if (blinkT > d) { if (doubleBlink) { blinkT = 0.0001; doubleBlink = false; } else blinkT = -1; }
      }
      // gaze: small saccades around where it's looking
      sacT -= dt; if (sacT <= 0) { sacT = 0.5 + Math.random() * 1.6; gx = (Math.random() - 0.5) * 0.35; gy = (Math.random() - 0.5) * 0.25; }
      const lx = api.look.x, ly = api.look.y;
      rig.gazeX += (clamp(lx * 0.8 + gx, -1, 1) - rig.gazeX) * (1 - Math.exp(-dt * 20));
      rig.gazeY += (clamp(ly * 0.6 + gy, -1, 1) - rig.gazeY) * (1 - Math.exp(-dt * 20));
      // head: drift + look toward pointer + nods while talking
      const hf = api.headFollow;
      const yawT = hf * lx * 0.32 + Math.sin(t * 0.37) * 0.035 + Math.sin(t * 0.91) * 0.015;
      const pitchT = hf * -ly * 0.16 + Math.sin(t * 0.29 + 1) * 0.02 + sm.nod * 0.06 + Math.sin(t * 7) * sm.jaw * 0.008;
      rig.yaw += (yawT - rig.yaw) * (1 - Math.exp(-dt * 3.5));
      rig.pitch += (pitchT - rig.pitch) * (1 - Math.exp(-dt * 3.5));
      rig.roll = Math.sin(t * 0.23) * 0.02 + sm.nod * 0.01;
      // combine
      rig.jaw = clamp(sm.jaw + expr.jaw);
      rig.wide = clamp(sm.wide * 0.9, -1, 1);
      rig.upper = clamp(sm.upper);
      rig.smile = clamp(expr.smile * 1 + 0.06);
      rig.brows = clamp(sm.brows * 0.7 + expr.brows, -1, 1);
      rig.eyesWide = clamp(expr.eyesWide + sm.brows * 0.2);
      rig.blinkL = clamp(blink + expr.wink * 0);
      rig.blinkR = clamp(Math.max(blink, expr.wink));
    },
  };
  return api;
}

/** Turn decoded speech audio into per-10ms mouth features {open, bright, emph}. */
export function speechFeatures(buffer) {
  const x = buffer.getChannelData(0), sr = buffer.sampleRate, hop = Math.round(sr * 0.01);
  const frames = [];
  for (let s = 0; s + hop <= x.length; s += hop) {
    let e = 0, d = 0;
    for (let k = s; k < s + hop; k++) { e += x[k] * x[k]; const df = x[k] - (k ? x[k - 1] : 0); d += df * df; }
    const rms = Math.sqrt(e / hop), drm = Math.sqrt(d / hop);
    frames.push({ rms, bright: rms > 1e-4 ? drm / rms : 0 });
  }
  const peak = Math.max(1e-3, ...frames.map(f => f.rms));
  return frames.map((f, i) => {
    const db = 20 * Math.log10(f.rms / peak + 1e-6);
    const open = clamp((db + 34) / 28) ** 1.1;
    // brightness ~0.1 (oo/oh) .. ~1+ (ee, s, f)
    const bright = clamp((f.bright - 0.35) * 2.2, -1, 1);
    let local = 0, k0 = Math.max(0, i - 25), k1 = Math.min(frames.length, i + 25);
    for (let k = k0; k < k1; k++) local += frames[k].rms; local /= (k1 - k0);
    const emph = clamp((f.rms / (local + 1e-6) - 1.25) * 1.5);
    const sib = f.bright > 1.1 && open < 0.6; // s/sh/f: teeth together
    return { open: sib ? open * 0.35 : open, bright, emph };
  });
}

/** Live mouth features from an AnalyserNode (mic). */
export function liveFeatures(analyser, buf) {
  analyser.getFloatTimeDomainData(buf);
  let e = 0, d = 0;
  for (let k = 0; k < buf.length; k++) { e += buf[k] * buf[k]; const df = buf[k] - (k ? buf[k - 1] : 0); d += df * df; }
  const rms = Math.sqrt(e / buf.length), drm = Math.sqrt(d / buf.length);
  const db = 20 * Math.log10(rms + 1e-7);
  const open = clamp((db + 50) / 28);
  return { open, bright: clamp(((rms > 1e-4 ? drm / rms : 0) - 0.35) * 2.2, -1, 1), emph: clamp((db + 22) / 10) };
}
