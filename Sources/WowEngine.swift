import AppKit
import CoreVideo
import Metal
import QuartzCore
import simd

// Wow Factor, the drawing half (what plays when is in Wow.swift).
//
// One idea carries every effect: Ollie's orb is a light, and things happen because that light goes and does them. It
// runs round a window's edge, bends the screen where it presses, reads a page line by line, and pulls a closed window
// back into itself as dust. All of it is Metal, drawn into a click-through layer over the screen.
//
// Colors are Display P3 values as the screen shows them, premultiplied: rgb with no alpha adds light, alpha dims what's
// under it. (Checked against the window server: result = rgb + (1 - alpha) * screen.) Values over 1 are real HDR on
// displays that have it, and plain white elsewhere, so nothing may depend on them.

typealias V2 = SIMD2<Float>
typealias V3 = SIMD3<Float>
typealias V4 = SIMD4<Float>

/// Easing, all on 0…1.
enum WowEase {
    static func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
    static func out(_ x: Double, _ p: Double = 3) -> Double { 1 - pow(1 - clamp(x), p) }
    static func `in`(_ x: Double, _ p: Double = 3) -> Double { pow(clamp(x), p) }
    static func inOut(_ x: Double, _ p: Double = 3) -> Double {
        let c = clamp(x)
        return c < 0.5 ? pow(2 * c, p) / 2 : 1 - pow(2 * (1 - c), p) / 2
    }
    static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = clamp((x - a) / (b - a))
        return t * t * (3 - 2 * t)
    }
    /// 0 → 1 → 0 with a quick rise.
    static func pulse(_ x: Double, rise: Double = 0.2) -> Double {
        x <= 0 || x >= 1 ? 0 : x < rise ? smooth(0, rise, x) : 1 - smooth(rise, 1, x)
    }
}

/// The light's colors: where it's brightest, along the line, and where it trails off.
struct WowLight: Equatable {
    var tip: V3, body: V3, tail: V3

    static func p3(_ hex: UInt32) -> V3 {
        let c = NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                        blue: CGFloat(hex & 255) / 255, alpha: 1).usingColorSpace(.displayP3) ?? .white
        return V3(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
    }
    init(tip: V3, body: V3, tail: V3) { self.tip = tip; self.body = body; self.tail = tail }
    /// From an orb palette (main, side, tip).
    init(_ hex: [UInt32]) {
        let main = Self.p3(hex.first ?? 0xFFFFFF)
        self.init(tip: Self.p3(hex.count > 2 ? hex[2] : 0xFFFFFF), body: main, tail: Self.p3(hex.count > 1 ? hex[1] : hex.first ?? 0xFFFFFF))
    }
    static let white = WowLight([0xF2F2F4, 0xA9A9B0, 0xFFFFFF])
    static let red = WowLight([0xFF5A52, 0xB3211B, 0xFFB4AF])
}

// MARK: - Shaders

enum WowShaders {
    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct Frame { float4 view; float4 info; };      // view: origin, size (points) · info: scale, time, brightest, -
    struct Q { float4 pos [[position]]; float2 p; };

    static float4 clipPos(float2 p, constant Frame& f) {
        float2 u = (p - f.view.xy) / f.view.zw;
        return float4(u.x * 2 - 1, 1 - u.y * 2, 0, 1);
    }
    vertex Q quad_v(uint i [[vertex_id]], constant Frame& f [[buffer(0)]], constant float4& r [[buffer(1)]]) {
        Q o; o.p = r.xy + float2(i & 1, i >> 1) * r.zw; o.pos = clipPos(o.p, f); return o;
    }

    static float hash1(float2 p) { p = fract(p * float2(0.1031, 0.1030)); p += dot(p, p.yx + 33.33); return fract((p.x + p.y) * p.x); }
    static float2 hash2(float2 p) { return float2(hash1(p), hash1(p + 57.31)); }
    static float noise(float2 p) {
        float2 i = floor(p), f = fract(p); f = f * f * (3 - 2 * f);
        return mix(mix(hash1(i), hash1(i + float2(1, 0)), f.x), mix(hash1(i + float2(0, 1)), hash1(i + float2(1, 1)), f.x), f.y);
    }
    static float grain(float4 pos) { return (hash1(pos.xy) - 0.5) / 255.0; }      // hides banding in the soft falloff

    // Light seen across its width: a hair-thin white-hot core, then a falloff in the light's own color. Red reaches a
    // touch further than blue, as through a real lens; without it white light looks like white paint.
    static float3 beam(float d, float w, float h, float k, float3 c, float cap) {
        float x = d / w;
        float core = exp(-x * x);
        float3 hh = h * float3(1.11, 1.0, 0.90);
        float3 g = 1.0 / (1.0 + (d * d) / (hh * hh));
        g *= g;
        return min(c * g * 0.5 * k + mix(c, float3(1), 0.75) * core * k * 1.55, float3(cap));
    }
    static float soft(float d, float h) { float g = 1.0 / (1.0 + (d * d) / (h * h)); return g * g; }
    // White light on a white page shows by its contrast: the page dims a little further out than the glow reaches. On a
    // dark window that can't be seen. More of it where the display can't go beyond white.
    static float dim(float d, float h, constant Frame& f) { return soft(d, h * 2.5) * mix(1.25, 0.85, saturate(f.info.z - 1)); }

    // Ollie's own windows float above the screen: whatever bends it, reads it or stands in for it leaves them alone.
    // 0 how many · then for each: center, half size · radius
    static float below(float2 p, constant float4* above) {
        float k = 1;
        for (int i = 0, n = int(above[0].x); i < n; i++) {
            float4 b = above[1 + 2 * i];
            float r = above[2 + 2 * i].x;
            float2 a = abs(p - b.xy) - (b.zw - r);
            k *= smoothstep(-0.5, 0.5, length(max(a, 0.0)) + min(max(a.x, a.y), 0.0) - r);
        }
        return k;
    }

    // A rounded box: distance to its outline (negative inside), and how far along it (clockwise from the top middle).
    static float2 outline(float2 q, float2 b, float r, thread float& P) {
        float sx = b.x - r, sy = b.y - r, arc = 1.5707963 * r, H = 2 * (sx + sy + arc);
        P = 2 * H;
        float2 a = abs(q) - float2(sx, sy);
        float d = length(max(a, 0.0)) + min(max(a.x, a.y), 0.0) - r;
        float x = abs(q.x), y = q.y, s;
        if (x > sx && y < -sy) s = sx + r * atan2(x - sx, -(y + sy));
        else if (x > sx && y > sy) s = sx + arc + 2 * sy + r * atan2(y - sy, x - sx);
        else {
            float right = b.x - x, top = y + b.y, bottom = b.y - y;
            s = right < min(top, bottom) ? sx + arc + (y + sy) : top < bottom ? x : H - x;
        }
        return float2(d, q.x >= 0 ? s : P - s);
    }

    // ── Light running round an outline ─────────────────────────────────────────────────────────────
    // 0 center, half size · 1 radius, start, reach, tail · 2 base, head, core, halo · 3 fade, wash, shade, meet · 4… tip, body, tail
    // 7 the two heads · 8 how much they light the surface, how far
    fragment float4 trace_f(Q in [[stage_in]], constant Frame& f [[buffer(0)]], constant float4* u [[buffer(2)]]) {
        float P;
        float2 ds = outline(in.p - u[0].xy, u[0].zw, u[1].x, P);
        float d = ds.x, far = abs(ds.y - u[1].y);
        far = min(far, P - far);
        float reach = u[1].z, tail = u[1].w, behind = reach - far;
        float lit = smoothstep(-2.0 - abs(d), 2.0 + abs(d), behind);                // round, not a wall across the page
        float trail = exp(-max(behind, 0.0) / tail);
        float lead = exp(-(behind * behind) / (u[2].w * u[2].w * 1.6)) * (1 - lit);     // the glow just ahead of the head
        float meet = u[3].w * exp(-(P * 0.5 - far) / 90.0);
        float k = (lit * (u[2].x + u[2].y * trail + meet) + lead * u[2].y * 0.7) * u[3].x;
        float3 c = mix(mix(u[6].rgb, u[5].rgb, saturate(trail * 2 + u[2].x)), u[4].rgb, saturate(trail * trail + meet));
        float w = u[2].z * (0.75 + 0.55 * trail);
        float3 light = beam(d, w, u[2].w, k, c, f.info.z);
        // The two heads light the surface they pass, like lamps held close to it; a press lights all of it.
        float in_ = smoothstep(0.5, -0.5, d);
        light += u[5].rgb * in_ * (u[8].x * (soft(length(in.p - u[7].xy), u[8].y) + soft(length(in.p - u[7].zw), u[8].y)) + u[3].y) * u[3].x;
        // A button or a field keeps a clean face: what dims is the page around it.
        float face = mix(1.0, mix(0.35, 1.0, smoothstep(18.0, 60.0, min(u[0].z, u[0].w))), smoothstep(0.0, -2.0, d));
        float shade = u[3].z * dim(d, u[2].w, f) * saturate(k * 1.4) * face * smoothstep(-10.0, 44.0, behind);      // it comes on behind the head: no edge
        return float4(light + grain(in.pos) * saturate(k), shade);
    }

    // ── The screen's rim while you talk ────────────────────────────────────────────────────────────
    // Your voice, drawn once round the screen: it leaves the notch as you say it and rolls down both sides.
    // 0 center, half · 1 radius, front, front glow, points a second · 2 base, voice, core, halo · 3 fade, shade, swell · 4… colors · 7 the panel
    static float2 said(float far, constant float4* u, constant float* voice) {    // level there, and how fast it changes along the edge
        float at = clamp(far / u[1].w * 60.0, 0.0, 126.0);
        int i = int(at);
        return float2(mix(voice[i], voice[i + 1], at - float(i)), (voice[i + 1] - voice[i]) * 60.0 / u[1].w);
    }
    static float reached(float far, constant float4* u) { return smoothstep(u[1].y + 60, u[1].y - 60, far); }
    static float tipAt(float far, constant float4* u) { float x = (far - u[1].y) / 110.0; return exp(-x * x) * u[1].z; }
    fragment float4 rim_f(Q in [[stage_in]], constant Frame& f [[buffer(0)]], constant float4* u [[buffer(2)]],
                          constant float* voice [[buffer(3)]]) {
        float P, r = u[1].x;
        float2 q = in.p - u[0].xy, b = u[0].zw, ds = outline(q, b, r, P);
        float e = max(-ds.x, 0.0), H = P * 0.5, far = min(ds.y, P - ds.y);
        float2 v = said(far, u, voice);
        float lit = reached(far, u), head = tipAt(far, u), along = saturate(far / H);
        float3 c = mix(mix(u[4].rgb, u[5].rgb, smoothstep(0.0, 0.4, along)), u[6].rgb, smoothstep(0.4, 1.0, along) * 0.75);
        float k = (lit * (u[2].x + u[2].y * v.x) + head) * u[3].x;
        float swell = u[3].z * v.x;
        float d = (e - 1.0 - swell) / sqrt(1 + pow(u[3].z * v.y, 2.0));
        float3 light = beam(d, u[2].z, u[2].w * (1 + 0.6 * v.x), k, mix(c, u[4].rgb, saturate(v.x + head)), f.info.z);
        // Between the line and the edge it's full of light; further in it fades. Each side on its own: no seams at the corners.
        float sx = b.x - r, sy = b.y - r, arc = 1.5707963 * r, x = min(abs(q.x), sx), y = clamp(q.y, -sy, sy);
        float3 fars = float3(x, sx + arc + y + sy, H - x), es = max(float3(q.y + b.y, b.x - abs(q.x), b.y - q.y), 0.0);
        float wide = 0;
        for (int i = 0; i < 3; i++) {
            float w = said(fars[i], u, voice).x, kk = reached(fars[i], u) * (u[2].x * 0.6 + u[2].y * w) + tipAt(fars[i], u);
            wide += kk * exp(-es[i] / (13 + 46 * w));
        }
        light += c * wide * 0.30 * u[3].x;
        float shade = u[3].y * saturate(soft(d, 20) * k + wide * 0.7 * u[3].x);
        float2 a = abs(in.p - u[7].xy) - u[7].zw;                              // the panel itself stays black
        float clear_ = smoothstep(-1.0, 7.0, length(max(a, 0.0)) + min(max(a.x, a.y), 0.0));
        return float4(light + grain(in.pos) * saturate(k), shade) * clear_;
    }

    // ── A wave through the screen ──────────────────────────────────────────────────────────────────
    // It starts as the outline of the thing that was pressed and keeps that shape as it spreads, so a wide button sends
    // out a wide wave. 0 center, half · 1 radius, distance, width, bend · 2 picture rect · 3 fade, glint, prism, caustic · 4 color, how dark the troughs get
    fragment float4 wave_f(Q in [[stage_in]], constant Frame& f [[buffer(0)]], constant float4* u [[buffer(2)]],
                           constant float4* above [[buffer(4)]], texture2d<float> shot [[texture(0)]]) {
        constexpr sampler S(filter::linear, address::clamp_to_edge);
        float2 q = in.p - u[0].xy, a = abs(q) - (u[0].zw - u[1].x), m = max(a, 0.0);
        float len = length(m), d = len + min(max(a.x, a.y), 0.0) - u[1].x;
        float2 n = len > 1e-4 ? m / len * sign(q) : (a.x > a.y ? float2(sign(q.x), 0) : float2(0, sign(q.y)));
        float x = (d - u[1].y) / u[1].z, env = exp(-x * x * 1.7);
        float slope = x * env * 2.4, curve = (1 - 3.4 * x * x) * env;
        float2 bend = n * slope * u[1].w;
        float k = u[3].z;
        float2 o = u[2].xy, z = u[2].zw;
        float3 c = float3(shot.sample(S, (in.p + bend * (1 + k) - o) / z).r, shot.sample(S, (in.p + bend - o) / z).g,
                          shot.sample(S, (in.p + bend * (1 - k) - o) / z).b);
        c *= 1 + u[3].w * (curve > 0 ? curve : curve * u[4].w);              // a lens gathers light at its crest
        float glint = pow(saturate(-slope * dot(n, normalize(float2(-0.4, -1.0))) * 1.25), 3.0) + 0.35 * pow(saturate(slope), 4.0);
        float mask = smoothstep(0.002, 0.02, env) * u[3].x;                      // whole wherever it bends: nothing is seen twice
        return float4(min(c * mask + u[4].rgb * glint * u[3].y * u[3].x, float3(f.info.z)), mask) * below(in.p, above);
    }

    // ── Light through empty space (comets, the line under the notch) ───────────────────────────────
    struct RP { float2 p; float2 n; float k; float w; };
    struct R { float4 pos [[position]]; float d; float k; float w; };
    vertex R ribbon_v(uint i [[vertex_id]], constant Frame& f [[buffer(0)]], constant RP* pts [[buffer(1)]], constant float4* u [[buffer(2)]]) {
        RP a = pts[i >> 1];
        float side = (i & 1) ? u[0].x : -u[0].w;
        R o; o.pos = clipPos(a.p + a.n * side, f); o.d = side; o.k = a.k; o.w = a.w; return o;
    }
    // 0 margin, halo, shade, margin inside a bend · 1… tip, body, tail
    fragment float4 ribbon_f(R in [[stage_in]], constant Frame& f [[buffer(0)]], constant float4* u [[buffer(2)]]) {
        float d = abs(in.d), k = max(in.k, 0.0), m = in.d < 0 ? u[0].w : u[0].x, cut = 1 - smoothstep(m * 0.62, m, d);
        float3 c = mix(mix(u[3].rgb, u[2].rgb, saturate(k * 1.6)), u[1].rgb, saturate(k * k));
        float3 light = beam(d, in.w, u[0].y, k, c, f.info.z) * cut;
        return float4(light + grain(in.pos) * saturate(k) * cut, u[0].z * soft(d, u[0].y * 1.5) * saturate(k * k * 1.3) * cut);
    }

    // ── A point of light ───────────────────────────────────────────────────────────────────────────
    // 0 center, core, halo · 1 gain, streak, shade, - · 2 tip · 3 body
    fragment float4 bloom_f(Q in [[stage_in]], constant Frame& f [[buffer(0)]], constant float4* u [[buffer(2)]]) {
        float2 q = in.p - u[0].xy;
        float d = length(q), k = u[1].x;
        float3 g = 1.0 / (1.0 + (d * d) / (u[0].w * u[0].w * float3(1.2, 1.0, 0.84)));
        float x = d / u[0].z;
        float3 light = u[3].rgb * g * g * 0.55 * k + mix(u[2].rgb, float3(1), 0.7) * exp(-x * x) * 1.6 * k;
        light += u[2].rgb * u[1].y * exp(-abs(q.y) / 0.9) * exp(-abs(q.x) / 150.0);
        float round = 1 - smoothstep(48, 88, u[1].y > 0 ? abs(q.y) : d);              // gone before the quad's edge
        return float4(min(light, float3(f.info.z)) + grain(in.pos) * saturate(k), u[1].z * dim(d, u[0].w, f) * saturate(k * 1.4)) * round;
    }

    // ── Reading a window: a line of light goes down it, and what's written there lights up ─────────
    fragment float4 edges_f(Q in [[stage_in]], constant Frame& f [[buffer(0)]], texture2d<float> t [[texture(0)]]) {
        constexpr sampler S(filter::linear, address::clamp_to_edge);
        float2 uv = (in.p - f.view.xy) / f.view.zw, px = 1.0 / float2(t.get_width(), t.get_height());
        float3 L = float3(0.3, 0.59, 0.11);
        #define T(dx, dy) dot(t.sample(S, uv + px * float2(dx, dy)).rgb, L)
        float tl = T(-1, -1), tc = T(0, -1), tr = T(1, -1), l = T(-1, 0), r = T(1, 0), bl = T(-1, 1), bc = T(0, 1), br = T(1, 1);
        float gx = tr + 2 * r + br - tl - 2 * l - bl, gy = bl + 2 * bc + br - tl - 2 * tc - tr;
        float g = smoothstep(0.10, 0.95, length(float2(gx, gy)));
        return float4(g, 0, 0, 1);
    }
    // 0 window rect · 1 line y, trail, radius, fade · 2 edges, line, shade, direction · 3… tip, body, tail
    fragment float4 scan_f(Q in [[stage_in]], constant Frame& f [[buffer(0)]], constant float4* u [[buffer(2)]],
                           constant float4* above [[buffer(4)]], texture2d<float> edges [[texture(0)]]) {
        constexpr sampler S(filter::linear, address::clamp_to_edge);
        float2 half_ = u[0].zw * 0.5, q = in.p - u[0].xy - half_, a = abs(q) - (half_ - u[1].z);
        float box = length(max(a, 0.0)) + min(max(a.x, a.y), 0.0) - u[1].z;
        float inside = 1 - smoothstep(-1.0, 0.0, box);
        float behind = (u[1].x - in.p.y) * u[2].w;                            // points since the line passed
        float past = behind >= 0 ? exp(-behind / u[1].y) : exp(-behind * behind / 220.0);
        float e = edges.sample(S, (in.p - u[0].xy) / u[0].zw).r;
        // Freshly read things sparkle out in order of a slow noise, so the glow doesn't fade like a gradient.
        float hold = saturate(past * 1.5 - 0.35 * noise(in.p * 0.06));
        float3 light = mix(u[5].rgb, u[3].rgb, saturate(past * 1.4)) * e * hold * u[2].x;
        float side = saturate((half_.x - abs(q.x)) / 70.0);
        light += beam(behind, 0.9, 13, u[2].y * (0.35 + 0.65 * side), u[4].rgb, f.info.z);
        float shade = u[2].z * (behind >= 0 ? exp(-behind / (u[1].y * 0.8)) : exp(-behind * behind / 300.0));
        return float4(min(light, float3(f.info.z)) + grain(in.pos) * past, shade) * inside * u[1].w * below(in.p, above);
    }

    // ── A window turning to dust and back ──────────────────────────────────────────────────────────
    // 0 rect · 1 columns, rows, 1 = it was under Ollie's windows, seconds · 2 home, spread, flight · 3 swirl, drift, stretch, 1 = coming together · 4 nearest, farthest · 5 body · 6 tip
    struct D { float4 pos [[position]]; float2 uv; float2 q; float glow; float fade; float loose; float shine; };
    static float2 dustAt(float2 p0, float2 home, float t, float2 r, constant float4* u) {
        float k = pow(t, 2.5), ang = u[3].x * k * (0.55 + 0.9 * r.y), c = cos(ang), s = sin(ang);
        float2 v = p0 - home;
        v = float2(v.x * c - v.y * s, v.x * s + v.y * c) * (1 - k);
        float a = noise(p0 * 0.0055) * 12.566 + (r.y - 0.5) * 2.4;
        return home + v + float2(cos(a), sin(a)) * u[3].y * (0.25 + 1.1 * r.x * r.x) * sin(3.14159 * min(t * 1.1, 1.0)) * (1 - k);
    }
    vertex D dust_v(uint i [[vertex_id]], uint n [[instance_id]], constant Frame& f [[buffer(0)]], constant float4* u [[buffer(2)]],
                    constant float4* above [[buffer(4)]]) {
        uint cols = uint(u[1].x);
        float2 cell = u[0].zw / u[1].xy, id = float2(n % cols, n / cols), p0 = u[0].xy + (id + 0.5) * cell, r = hash2(id + 0.5), home = u[2].xy;
        float near = saturate((length(p0 - home) - u[4].x) / max(u[4].y - u[4].x, 1.0));
        float start = (near * 0.8 + 0.2 * noise(p0 * 0.02) + 0.10 * r.x) / 1.1 * u[2].z;
        float t = saturate((u[1].w - start) / (u[2].w * (0.85 + 0.3 * r.y)));
        if (u[3].w > 0.5) t = 1 - t;
        float2 p = dustAt(p0, home, t, r, u), corner = float2(i & 1, i >> 1) - 0.5;
        float2 size = mix(cell, min(cell, float2(0.95 + 1.0 * r.x * r.x)), smoothstep(0.0, 0.40, t));
        float2 at = p + corner * size;
        if (t > 0.02 && t < 1) {                                              // in flight it's a streak along its path
            float2 dv = dustAt(p0, home, min(t + 0.02, 1.0), r, u) - p;
            float len = length(dv);
            if (len > 0.01) { dv /= len; at = p + dv * corner.x * (size.x + len * u[3].z) + float2(-dv.y, dv.x) * corner.y * size.y; }
        }
        D o;
        o.pos = clipPos(at, f);
        o.uv = (p0 + corner * cell - u[0].xy) / u[0].zw;
        o.q = corner;
        o.loose = smoothstep(0.0, 0.22, t);                                   // from a hard tile to a soft grain
        o.shine = mix(0.30, 1.5, r.y * r.y * r.y);                            // a few catch the light, most don't
        o.glow = smoothstep(0.25, 0.85, t);
        // Most of it burns off on the way; the rest makes it to the orb.
        o.fade = r.x < 0.42 ? 1 - smoothstep(0.80, 0.985, t) : 1 - smoothstep(0.10 + 0.5 * r.y, 0.30 + 0.5 * r.y, t);
        if (o.fade <= 0 || (u[1].z > 0.5 && below(p0, above) < 0.5)) o.pos = float4(2, 2, 0, 1);
        return o;
    }
    fragment float4 dust_f(D in [[stage_in]], constant Frame& f [[buffer(0)]], constant float4* u [[buffer(2)]], texture2d<float> shot [[texture(0)]]) {
        constexpr sampler S(filter::linear, address::clamp_to_edge);
        float4 c = shot.sample(S, in.uv);
        float lum = dot(c.rgb, float3(0.3, 0.59, 0.11));
        float3 light = mix(u[5].rgb, u[6].rgb, lum) * (0.5 + 0.7 * lum) * c.a * in.shine;
        float2 a = abs(in.q);
        float grainy = smoothstep(0.5, 0.16, a.y) * smoothstep(0.5, 0.05, a.x);
        float k = in.fade * mix(1.0, grainy, in.loose);
        return float4(mix(c.rgb * mix(1.0, 0.75 + 0.35 * in.shine, in.loose), light, in.glow), c.a * (1 - 0.9 * in.glow)) * k;
    }

    // ── Writing: light at the caret, and what it just wrote still glowing ─────────────────────────────
    // 0 caret x, line top, line bottom, where the glow ends · 1 gain, shade, -, - · 2 tip · 3 body
    fragment float4 ink_f(Q in [[stage_in]], constant Frame& f [[buffer(0)]], constant float4* u [[buffer(2)]]) {
        float half_ = max(4.0, (u[0].z - u[0].y) * 0.5), v = (in.p.y - (u[0].y + u[0].z) * 0.5) / half_, back = u[0].x - in.p.x;
        float line = exp(-v * v * 1.35), wrote = back >= 0 ? smoothstep(u[0].w, u[0].x + 0.5, in.p.x) : exp(-back * back / 18.0);
        wrote *= wrote;
        float3 light = mix(u[3].rgb, u[2].rgb, wrote) * wrote * line * 0.62;
        light += beam(back, 0.8, 5.5, exp(-v * v * 0.9) * 1.1, u[2].rgb, f.info.z);
        float shade = u[1].y * (wrote * line + 0.55 * soft(length(float2(back, v * 7.0)), 10));
        return float4(min(light, float3(f.info.z)) + grain(in.pos) * wrote, shade) * u[1].x;
    }

    // A picture of a window, plain (the moment between its going and its turning to dust).
    fragment float4 plain_f(Q in [[stage_in]], constant float4* u [[buffer(2)]], constant float4* above [[buffer(4)]],
                            texture2d<float> shot [[texture(0)]]) {
        constexpr sampler S(filter::linear, address::clamp_to_edge);
        return shot.sample(S, (in.p - u[0].xy) / u[0].zw) * u[1].x * below(in.p, above);
    }
    """#
}

// MARK: - The GPU

final class WowGPU {
    static let shared = WowGPU()
    static let format = MTLPixelFormat.rgba16Float
    static let space = CGColorSpace(name: CGColorSpace.extendedDisplayP3)!

    private(set) var device: MTLDevice!
    private(set) var queue: MTLCommandQueue!
    private var pipes: [String: MTLRenderPipelineState] = [:]
    private var cache: CVMetalTextureCache?
    private let lock = NSLock()
    private var state = 0           // 0 not yet, 1 ready, -1 no Metal here
    var ready: Bool { lock.lock(); defer { lock.unlock() }; return state == 1 }

    /// Compiles the shaders (~0.1–0.3 s the first time). Call off the main thread; later calls return at once.
    @discardableResult func prepare() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == 0 else { return state == 1 }
        state = -1
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return false }
        device = d; queue = q
        CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
        do {
            let lib = try d.makeLibrary(source: WowShaders.source, options: nil)
            for (v, f, fmt) in [("quad_v", "trace_f", Self.format), ("quad_v", "rim_f", Self.format), ("quad_v", "wave_f", Self.format),
                                ("ribbon_v", "ribbon_f", Self.format), ("quad_v", "bloom_f", Self.format), ("quad_v", "scan_f", Self.format),
                                ("quad_v", "edges_f", .r8Unorm), ("dust_v", "dust_f", Self.format), ("quad_v", "plain_f", Self.format),
                                ("quad_v", "ink_f", Self.format)] {
                let p = MTLRenderPipelineDescriptor()
                p.vertexFunction = lib.makeFunction(name: v)
                p.fragmentFunction = lib.makeFunction(name: f)
                let c = p.colorAttachments[0]!
                c.pixelFormat = fmt
                if fmt == Self.format {
                    c.isBlendingEnabled = true
                    c.sourceRGBBlendFactor = .one; c.destinationRGBBlendFactor = .oneMinusSourceAlpha
                    c.sourceAlphaBlendFactor = .one; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                }
                pipes[f] = try d.makeRenderPipelineState(descriptor: p)
            }
            state = 1
        } catch {
            WowGPU.report("shaders: \(error.localizedDescription)")
        }
        return state == 1
    }
    /// Where trouble is written (Ollie's log; the scratch renderer prints).
    static var report: (String) -> Void = { print($0) }

    func pipe(_ name: String) -> MTLRenderPipelineState? { pipes[name] }

    /// A captured picture as a texture, without copying it. Keep the returned box alive while it's drawn.
    func texture(_ b: CVPixelBuffer) -> WowPicture? {
        guard let cache else { return nil }
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, b, nil, .bgra8Unorm, CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), 0, &t)
        guard let t, let m = CVMetalTextureGetTexture(t) else { return nil }
        return WowPicture(m, keep: [t, b])
    }

    func texture(_ img: CGImage) -> WowPicture? {
        let w = img.width, h = img.height
        guard device != nil, w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
              space: CGColorSpace(name: CGColorSpace.displayP3)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        guard let data = ctx.data, let t = device.makeTexture(descriptor: d) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        return WowPicture(t, keep: [])
    }

    /// What's written in a picture: its edges, for the reading light.
    func edges(of pic: WowPicture) -> WowPicture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: pic.tex.width, height: pic.tex.height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        guard let out = device.makeTexture(descriptor: d), let cb = queue.makeCommandBuffer(), let pipe = pipe("edges_f") else { return nil }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = out
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }
        var f = WowFrame(view: V4(0, 0, 1, 1), info: V4(1, 0, 1, 0)), r = V4(0, 0, 1, 1)
        enc.setRenderPipelineState(pipe)
        enc.setVertexBytes(&f, length: MemoryLayout<WowFrame>.stride, index: 0)
        enc.setVertexBytes(&r, length: 16, index: 1)
        enc.setFragmentBytes(&f, length: MemoryLayout<WowFrame>.stride, index: 0)
        enc.setFragmentTexture(pic.tex, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cb.addCompletedHandler { _ in withExtendedLifetime(pic) {} }
        cb.commit()
        return WowPicture(out, keep: [])
    }
}

/// A texture and whatever has to stay alive with it.
final class WowPicture {
    let tex: MTLTexture
    private let keep: [Any]
    init(_ t: MTLTexture, keep: [Any]) { tex = t; self.keep = keep }
}

struct WowFrame { var view: V4; var info: V4 }
/// One of Ollie's own windows, as it looks (without the room its window keeps around it).
struct WowCard { var rect: CGRect, radius: CGFloat }
struct WowPoint { var p: V2; var n: V2; var k: Float; var w: Float }

// MARK: - One frame being drawn

struct WowPass {
    let enc: MTLRenderCommandEncoder
    let gpu: WowGPU
    var frame: WowFrame
    let now: Double

    /// `above`: Ollie's own windows (the first 12; there are never that many).
    init(enc: MTLRenderCommandEncoder, gpu: WowGPU, view: CGRect, scale: CGFloat, bright: Float, now: Double, above: [WowCard] = []) {
        self.enc = enc; self.gpu = gpu; self.now = now
        frame = WowFrame(view: V4(Float(view.minX), Float(view.minY), Float(view.width), Float(view.height)),
                         info: V4(Float(scale), Float(now.truncatingRemainder(dividingBy: 1000)), bright, 0))
        enc.setVertexBytes(&frame, length: MemoryLayout<WowFrame>.stride, index: 0)
        enc.setFragmentBytes(&frame, length: MemoryLayout<WowFrame>.stride, index: 0)
        let cards = above.prefix(12), u = [V4(Float(cards.count), 0, 0, 0)] + cards.flatMap { [$0.rect.middleHalf, V4(Float($0.radius), 0, 0, 0)] }
        u.withUnsafeBytes { b in
            enc.setVertexBytes(b.baseAddress!, length: b.count, index: 4)
            enc.setFragmentBytes(b.baseAddress!, length: b.count, index: 4)
        }
    }

    private func set(_ u: [V4]) {
        u.withUnsafeBytes { b in
            enc.setVertexBytes(b.baseAddress!, length: b.count, index: 2)
            enc.setFragmentBytes(b.baseAddress!, length: b.count, index: 2)
        }
    }
    func quad(_ pipe: String, _ r: CGRect, _ u: [V4], _ tex: WowPicture? = nil, floats: [Float]? = nil) {
        guard let p = gpu.pipe(pipe) else { return }
        enc.setRenderPipelineState(p)
        var q = r.v4
        enc.setVertexBytes(&q, length: 16, index: 1)
        set(u)
        if let floats { enc.setFragmentBytes(floats, length: floats.count * 4, index: 3) }
        if let tex { enc.setFragmentTexture(tex.tex, index: 0) }
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }
    /// A line of light along `pts` (at most 160 points).
    /// `inner`: how far it may reach on the inside of its bends (less than their radius, or it folds over itself).
    func ribbon(_ pts: [WowPoint], halo: Float, shade: Float, _ l: WowLight, margin: Float = 0, inner: Float = 0) {
        guard pts.count > 1, pts.count <= 160, let p = gpu.pipe("ribbon_f") else { return }
        enc.setRenderPipelineState(p)
        pts.withUnsafeBytes { enc.setVertexBytes($0.baseAddress!, length: $0.count, index: 1) }
        let m = margin > 0 ? margin : halo * 4.5
        set([V4(m, halo, shade, inner > 0 ? inner : m)] + l.v4)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: pts.count * 2)
    }
    func dust(_ u: [V4], _ tex: WowPicture, count: Int) {
        guard count > 0, let p = gpu.pipe("dust_f") else { return }
        enc.setRenderPipelineState(p)
        set(u)
        enc.setFragmentTexture(tex.tex, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
    }
}

extension WowLight {
    var v4: [V4] { [V4(tip, 0), V4(body, 0), V4(tail, 0)] }
}
extension CGRect {
    var v4: V4 { V4(Float(minX), Float(minY), Float(width), Float(height)) }
    var middleHalf: V4 { V4(Float(midX), Float(midY), Float(width / 2), Float(height / 2)) }
}
extension CGPoint { var v2: V2 { V2(Float(x), Float(y)) } }

// MARK: - Effects

/// One thing playing. Times are on the display's clock (`CACurrentMediaTime`); it draws nothing before `t0`.
/// Positions are global points, top-left origin.
class WowFX {
    var t0: Double
    var life: Double
    /// Drawn in this order: what bends or replaces the screen first, light on top.
    var layer: Int { 2 }
    /// Everything it may touch, to pick the displays it's on.
    var area: CGRect { .infinite }
    init(t0: Double, life: Double) { self.t0 = t0; self.life = life }
    func draw(_ p: WowPass, _ t: Double) {}
    func over(_ now: Double) -> Bool { now > t0 + life }
    /// Nothing to draw until something changes: the display can rest.
    var idle: Bool { false }
}

/// Bends what's on screen. Its picture is taken again and again while it runs (`Wow.follow`): a page that scrolls, moves or
/// closes under it is never shown as it was.
class WowRipple: WowFX {
    private(set) var picture: WowPicture?, pictureRect = CGRect.zero
    private var before: WowPicture?                                       // a frame with it may still be on its way
    /// When the window it started in moved or went away.
    var adrift: Double?
    func look(_ p: WowPicture, _ r: CGRect) { before = picture; picture = p; pictureRect = r }
}

/// Light runs both ways round a window (or a card, a button) from where it came in, meets on the far side, and fades.
final class WowTrace: WowFX {
    let rect: CGRect, radius: CGFloat, light: WowLight
    let run: Double, fade: Double, gain: Float, core: Float, halo: Float, start: Float
    private(set) var hold: Double
    /// Where the outline comes from, when the window was moved: it glides from there.
    var from: CGRect?

    init(_ rect: CGRect, radius: CGFloat, light: WowLight, t0: Double, from entry: CGPoint? = nil, run: Double = 0.5, hold: Double = 0.16,
         fade: Double = 0.55, gain: Float = 1, core: Float = 1.1, halo: Float = 9) {
        self.rect = rect; self.light = light; self.run = run; self.hold = hold; self.fade = fade; self.gain = gain; self.core = core; self.halo = halo
        self.radius = min(radius, min(rect.width, rect.height) / 2)
        start = entry.map { Self.place($0, on: rect, radius: min(radius, min(rect.width, rect.height) / 2)) } ?? 0
        super.init(t0: t0, life: run + hold + fade)
    }
    override var area: CGRect { rect.union(from ?? rect).insetBy(dx: -70, dy: -70) }
    /// Stay lit until then (typing that goes on).
    func keep(until: Double) { hold = max(hold, until - t0 - run); life = run + hold + fade }
    private var gone = Double.infinity
    /// What it's round just moved or went away: out in a blink.
    func letGo(_ now: Double) { gone = min(gone, max(0, now - t0)); life = min(life, gone + 0.13) }

    /// How far along the outline (clockwise from the top middle) the light touches down, coming from `p`.
    static func place(_ p: CGPoint, on r: CGRect, radius: CGFloat) -> Float {
        let sx = r.width / 2 - radius, sy = r.height / 2 - radius, arc = CGFloat.pi / 2 * radius, H = 2 * (sx + sy + arc)
        let q = CGPoint(x: p.x - r.midX, y: p.y - r.midY)
        // The side it's beyond the most: above, below, or beside.
        let above = -q.y - r.height / 2, below = q.y - r.height / 2, beside = abs(q.x) - r.width / 2
        let s: CGFloat = beside > max(above, below) ? sx + arc + min(max(q.y, -sy), sy) + sy : above >= below ? min(abs(q.x), sx) : H - min(abs(q.x), sx)
        return Float(q.x >= 0 ? s : 2 * H - s)
    }
    /// The point at `place` on the outline.
    static func touch(_ p: CGPoint, on r: CGRect, radius: CGFloat) -> CGPoint {
        let sx = r.width / 2 - radius, sy = r.height / 2 - radius
        let q = CGPoint(x: p.x - r.midX, y: p.y - r.midY)
        let above = -q.y - r.height / 2, below = q.y - r.height / 2, beside = abs(q.x) - r.width / 2
        if beside > max(above, below) { return CGPoint(x: q.x >= 0 ? r.maxX : r.minX, y: r.midY + min(max(q.y, -sy), sy)) }
        return CGPoint(x: r.midX + min(max(q.x, -sx), sx), y: above >= below ? r.minY : r.maxY)
    }

    /// The point `s` along the outline (clockwise from the top middle).
    static func point(_ s: CGFloat, on r: CGRect, radius: CGFloat) -> CGPoint {
        let sx = r.width / 2 - radius, sy = r.height / 2 - radius, arc = CGFloat.pi / 2 * radius, H = 2 * (sx + sy + arc)
        var u = s.truncatingRemainder(dividingBy: 2 * H); if u < 0 { u += 2 * H }
        let right = u <= H; if !right { u = 2 * H - u }
        var q: CGPoint
        if u < sx { q = CGPoint(x: u, y: -r.height / 2) }
        else if u < sx + arc { let a = (u - sx) / max(0.001, radius); q = CGPoint(x: sx + radius * sin(a), y: -sy - radius * cos(a)) }
        else if u < sx + arc + 2 * sy { q = CGPoint(x: r.width / 2, y: u - sx - arc - sy) }
        else if u < sx + 2 * arc + 2 * sy { let a = (u - sx - arc - 2 * sy) / max(0.001, radius); q = CGPoint(x: sx + radius * cos(a), y: sy + radius * sin(a)) }
        else { q = CGPoint(x: H - u, y: r.height / 2) }
        return CGPoint(x: r.midX + (right ? q.x : -q.x), y: r.midY + q.y)
    }

    override func draw(_ p: WowPass, _ t: Double) {
        let P = 2 * (2 * (rect.width / 2 - radius) + 2 * (rect.height / 2 - radius) + .pi * radius)
        let x = WowEase.inOut(t / run, 2.2), met = t - run
        let reach = Float(Double(P / 2) * x) + (met > 0 ? 40 : 0)
        let tail = Float(max(26, min(260, P * 0.11)))
        let fade = Float((1 - WowEase.smooth(run + hold, run + hold + self.fade, t)) * (t < gone ? 1 : 1 - WowEase.clamp((t - gone) / 0.13))) * gain
        let head = Float(met > 0 ? max(0, 1 - met / 0.16) : 1) * 1.25
        let meet = Float(met > 0 ? exp(-met / 0.15) * WowEase.smooth(0, 0.03, met) * 1.5 : 0)
        var r = rect
        var echoes: [(CGRect, Float)] = []
        if let from {   // it slid here: the outline travels with it, a few after-images behind
            func at(_ t: Double) -> CGRect { from.mix(rect, WowEase.inOut(t / (run * 0.8), 2.6)) }
            r = at(t)
            if t < run { for i in 1...3 { echoes.append((at(t - Double(i) * 0.014), 0.2 / Float(i))) } }
        }
        let c = light.v4
        for (e, k) in echoes {
            p.quad("trace_f", e.insetBy(dx: -40, dy: -40), [e.middleHalf, V4(Float(radius), 0, 1e6, 1), V4(k, 0, core, halo), V4(fade, 0, 0, 0)] + c + [.zero, V4(0, 1, 0, 0)])
        }
        let base: Float = from == nil ? 0.42 : 0.85
        let h1 = Self.point(CGFloat(start + reach), on: r, radius: radius), h2 = Self.point(CGFloat(start - reach), on: r, radius: radius)
        let lamp = from == nil ? Float(WowEase.smooth(0, 0.08, t)) * (0.15 * head + 0.10 * meet) : 0, throwTo = Float(min(150, max(40, min(r.width, r.height) * 0.30)))
        p.quad("trace_f", r.insetBy(dx: -70, dy: -70),
               [r.middleHalf, V4(Float(radius), start, from == nil ? reach : 1e6, tail), V4(base, from == nil ? head : 0, core, halo),
                V4(fade, 0, 0.34, meet)] + c + [V4(Float(h1.x), Float(h1.y), Float(h2.x), Float(h2.y)), V4(lamp, throwTo, 0, 0)])
    }
}

/// Light crossing the screen: from the orb to where it's needed, from one press to the next, and home again.
final class WowFlight: WowFX {
    let a: CGPoint, b: CGPoint, light: WowLight, bow: CGFloat, gain: Float
    init(_ a: CGPoint, _ b: CGPoint, light: WowLight, t0: Double, time: Double, bow: CGFloat = 0.16, gain: Float = 1) {
        self.a = a; self.b = b; self.light = light; self.bow = bow; self.gain = gain
        super.init(t0: t0, life: time + 0.16)
        fly = time
    }
    private var fly = 0.3
    override var area: CGRect { CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)).insetBy(dx: -90, dy: -90) }

    override func draw(_ p: WowPass, _ t: Double) {
        let dx = b.x - a.x, dy = b.y - a.y, len = max(1, hypot(dx, dy))
        // It leaves bending one way and comes in straight, like something with weight.
        let side: CGFloat = dx >= 0 ? 1 : -1
        let c = CGPoint(x: a.x + dx * 0.32 - dy / len * len * bow * side, y: a.y + dy * 0.62 + dx / len * len * bow * side)
        let head = WowEase.inOut(t / fly, 1.9), done = WowEase.clamp((t - fly) / 0.16)
        let tail = 0.16 + 0.34 * sin(.pi * WowEase.clamp(t / fly)), n = 72
        var pts: [WowPoint] = []
        pts.reserveCapacity(n)
        for i in 0..<n {
            let u = Double(i) / Double(n - 1), v = 1 - u
            let x = v * v * a.x + 2 * v * u * c.x + u * u * b.x, y = v * v * a.y + 2 * v * u * c.y + u * u * b.y
            let tx = 2 * v * (c.x - a.x) + 2 * u * (b.x - c.x), ty = 2 * v * (c.y - a.y) + 2 * u * (b.y - c.y), tl = max(0.001, hypot(tx, ty))
            let back = head - u
            let k = back >= 0 ? exp(-back / tail * 3.2) : exp(-pow(back * len / 9, 2))
            let ends = WowEase.smooth(0, 0.03, u) * (1 - done)
            pts.append(WowPoint(p: V2(Float(x), Float(y)), n: V2(Float(-ty / tl), Float(tx / tl)),
                                k: Float(k * ends) * 1.25 * gain, w: Float(0.8 + 2.0 * max(0, 1 - back / tail * 2) * (back >= 0 ? 1 : k))))
        }
        p.ribbon(pts, halo: 9.5, shade: 0.4, light)
        let at = pts[min(n - 1, max(0, Int(head * Double(n - 1))))]
        let glow = Float(WowEase.smooth(0, 0.08, t / fly) * (1 - done)) * gain
        p.quad("bloom_f", CGRect(x: CGFloat(at.p.x) - 110, y: CGFloat(at.p.y) - 110, width: 220, height: 220),
               [V4(at.p.x, at.p.y, 3.4, 13), V4(glow, 0, 0.36, 0), V4(light.tip, 0), V4(light.body, 0)])
    }
}

/// A press: the thing itself lights up, and a wave in its own shape bends the screen around it.
final class WowPress: WowRipple {
    let rect: CGRect, radius: CGFloat, light: WowLight, reach: CGFloat, strength: Float
    init(_ rect: CGRect, radius: CGFloat, light: WowLight, t0: Double, strength: Float = 1) {
        self.rect = rect; self.radius = min(radius, min(rect.width, rect.height) / 2); self.light = light; self.strength = strength
        reach = min(150, max(84, 60 + min(rect.width, rect.height) * 0.9))
        super.init(t0: t0, life: 0.68)
    }
    override var layer: Int { 1 }
    override var area: CGRect { rect.insetBy(dx: -reach - 60, dy: -reach - 60) }

    override func draw(_ p: WowPass, _ t: Double) {
        let x = t / life, go = WowEase.out(x, 2.4)
        if let picture {
            // It lies flat again before its picture goes, so nothing is seen twice.
            let fade = Float((1 - WowEase.smooth(0.84, 1, x)) * WowEase.smooth(0, 0.05, x)), calm = Float(1 - WowEase.smooth(0.34, 0.84, x))
            let r = rect.insetBy(dx: -reach - 44, dy: -reach - 44)
            p.quad("wave_f", r, [rect.middleHalf, V4(Float(radius), Float(Double(reach) * go), 16 + 12 * Float(go), 9 * strength * calm * Float(WowEase.smooth(0, 0.16, x))),
                                 pictureRect.v4, V4(fade, 0.02 * strength * calm, 0.24, 0.10 * calm), V4(light.tip, 0.12)], picture)
        }
        let here = adrift.map { 1 - WowEase.smooth(0, 0.08, p.now - $0) } ?? 1                 // no outline where a button used to be
        let k = Float(exp(-t / 0.17) * WowEase.smooth(0, 0.025, t) * here), line = Float((1 - WowEase.smooth(0.3, 0.95, x)) * here)
        let c = light.v4
        p.quad("trace_f", rect.insetBy(dx: -64, dy: -64), [rect.middleHalf, V4(Float(radius), 0, 1e6, 1e6), V4(line * 0.85 + k * 0.6, 0, 0.9, 6.5),
                                                          V4(1, 0.30 * k, 0.4, 0)] + c + [.zero, V4(0, 1, 0, 0)])
    }
}

/// One wave down the whole screen from the notch: the end of a job.
final class WowWave: WowRipple {
    let from: CGRect, screen: CGRect, light: WowLight, strength: Float, glint: Float
    init(from: CGRect, screen: CGRect, light: WowLight, picture: WowPicture, t0: Double, strength: Float = 1, glint: Float = 0.20) {
        self.from = from; self.screen = screen; self.light = light; self.strength = strength; self.glint = glint
        super.init(t0: t0, life: 1.05)
        look(picture, screen)
    }
    override var layer: Int { 0 }
    override var area: CGRect { screen }
    override func draw(_ p: WowPass, _ t: Double) {
        let x = t / life, go = WowEase.out(x, 1.7)
        let far = hypot(screen.width / 2, screen.height) * 1.02
        let fade = Float((1 - WowEase.smooth(0.88, 1, x)) * WowEase.smooth(0, 0.04, x)), calm = Float(1 - WowEase.smooth(0.5, 0.9, x))
        p.quad("wave_f", screen, [from.middleHalf, V4(20, Float(far * go), 46 + 74 * Float(go), (26 - 9 * Float(x)) * strength * calm),
                                  screen.v4, V4(fade, glint * strength * calm, 0.26, 0.11 * calm), V4(light.tip, 0.75)], picture)
    }
}

/// Reading a window: a line of light goes down it and what's written there lights up as it passes.
final class WowScan: WowFX {
    let rect: CGRect, radius: CGFloat, light: WowLight, edges: WowPicture, gain: Float
    /// When what it reads moved on: it stops there.
    var left: Double?
    init(_ rect: CGRect, radius: CGFloat, light: WowLight, edges: WowPicture, t0: Double, time: Double = 0.95, gain: Float = 1) {
        self.rect = rect; self.radius = radius; self.light = light; self.edges = edges; self.gain = gain
        super.init(t0: t0, life: time + 0.35)
        sweep = time
    }
    private var sweep = 0.95
    override var area: CGRect { rect }
    override func draw(_ p: WowPass, _ t: Double) {
        let y = rect.minY - 20 + (rect.height + 60) * WowEase.inOut(t / sweep, 1.5)
        let fade = Float((1 - WowEase.smooth(sweep * 0.9, life, t)) * WowEase.smooth(0, 0.06, t) * (left.map { 1 - WowEase.smooth(0, 0.1, p.now - $0) } ?? 1))
        p.quad("scan_f", rect, [rect.v4, V4(Float(y), Float(min(150, rect.height * 0.26)), Float(radius), fade), V4(1.2 * gain, 0.95 * gain, 0.36, 1)] + light.v4, edges)
    }
}

/// Typing: the light sits at the caret and writes. Each letter comes out of it glowing and cools down as it moves on.
final class WowInk: WowFX {
    let light: WowLight
    private var at: CGRect, x: CGFloat, tail: CGFloat, last = 0.0, moved: Double
    /// `at` is the caret (its line's height).
    init(_ at: CGRect, light: WowLight, t0: Double) {
        self.at = at; self.light = light; x = at.minX; tail = at.minX; moved = t0
        super.init(t0: t0, life: .infinity)
    }
    /// The caret is here now. On another line the glow starts over from the line's start.
    func write(_ to: CGRect, lineStart: CGFloat, now: Double) {
        guard abs(to.minX - at.minX) > 0.4 || abs(to.minY - at.minY) > 0.4 else { return }
        if abs(to.midY - at.midY) > max(4, at.height * 0.6) { tail = min(lineStart, to.minX); x = tail }
        else if to.minX < at.minX { tail = to.minX; x = to.minX }       // deleting, or it jumped back
        at = to; moved = now
    }
    override var area: CGRect { .infinite }                             // it may wander anywhere in the window
    override func over(_ now: Double) -> Bool { now > moved + 0.75 }
    override func draw(_ p: WowPass, _ t: Double) {
        let dt = min(0.05, max(0, t - last)); last = t
        x += (at.minX - x) * CGFloat(1 - exp(-dt * 42))
        tail += (x - tail) * CGFloat(1 - exp(-dt * 3.4))
        let gain = Float(WowEase.smooth(0, 0.08, t) * (1 - WowEase.smooth(0.35, 0.7, p.now - moved)))
        let r = CGRect(x: tail - 8, y: at.minY - 26, width: x - tail + 60, height: at.height + 52)
        p.quad("ink_f", r, [V4(Float(x), Float(at.minY), Float(at.maxY), Float(tail - 6)), V4(gain, 0.34, 0, 0), V4(light.tip, 0), V4(light.body, 0)])
    }
}

/// A picture laid exactly over the thing it shows, so that thing can go unseen just before it turns to dust.
final class WowHold: WowFX {
    let rect: CGRect, picture: WowPicture
    init(_ rect: CGRect, picture: WowPicture, t0: Double, life: Double) {
        self.rect = rect; self.picture = picture
        super.init(t0: t0, life: life)
    }
    override var layer: Int { 1 }
    override var area: CGRect { rect }
    override func draw(_ p: WowPass, _ t: Double) { p.quad("plain_f", rect, [rect.v4, V4(1, 0, 0, 0)], picture) }
}

/// A closed window (its last picture) comes apart and streams into the orb; or a card is put together out of it.
final class WowDust: WowFX {
    let rect: CGRect, home: CGPoint, light: WowLight, picture: WowPicture, gathering: Bool, under: Bool
    private let cols: Int, rows: Int, near: Float, far: Float, spread: Double, flight: Double
    /// `under`: another app's window, so parts of it can be behind Ollie's own.
    init(_ rect: CGRect, picture: WowPicture, home: CGPoint, light: WowLight, t0: Double, gathering: Bool = false, under: Bool = false, budget: Int = 150_000, quick: Double = 1) {
        self.rect = rect; self.home = home; self.light = light; self.picture = picture; self.gathering = gathering; self.under = under
        let c = max(1.5, (rect.width * rect.height / CGFloat(budget)).squareRoot())
        cols = max(1, Int((rect.width / c).rounded(.up))); rows = max(1, Int((rect.height / c).rounded(.up)))
        let nx = max(rect.minX - home.x, 0, home.x - rect.maxX), ny = max(rect.minY - home.y, 0, home.y - rect.maxY)
        near = Float(hypot(nx, ny))
        far = Float(hypot(max(abs(rect.minX - home.x), abs(rect.maxX - home.x)), max(abs(rect.minY - home.y), abs(rect.maxY - home.y))))
        spread = (gathering ? 0.26 : 0.52) * quick; flight = (gathering ? 0.40 : 0.62) * quick
        super.init(t0: t0, life: spread + flight * 1.15 + 0.02)
    }
    override var layer: Int { 1 }
    override var area: CGRect { rect.union(CGRect(x: home.x - 60, y: home.y - 60, width: 120, height: 120)).insetBy(dx: -90, dy: -90) }
    override func draw(_ p: WowPass, _ t: Double) {
        p.dust([rect.v4, V4(Float(cols), Float(rows), under ? 1 : 0, Float(t)), V4(Float(home.x), Float(home.y), Float(spread), Float(flight)),
                V4(home.x < rect.midX ? 0.55 : -0.55, gathering ? 18 : 38, 1.0, gathering ? 1 : 0), V4(near, far, 0, 0), V4(light.body, 0), V4(light.tip, 0)],
               picture, count: cols * rows)
        // The orb takes it in (or gives it out).
        let x = t / life, k = Float(gathering ? WowEase.pulse(x * 1.5, rise: 0.2) : WowEase.smooth(0.3, 0.75, x) * (1 - WowEase.smooth(0.9, 1, x)))
        p.quad("bloom_f", CGRect(x: home.x - 110, y: home.y - 90, width: 220, height: 180),
               [V4(Float(home.x), Float(home.y), 7, 26), V4(k * 0.95, 0, 0.12, 0), V4(light.tip, 0), V4(light.body, 0)])
    }
}

/// A burst at the orb: light leaving, light coming home.
final class WowFlare: WowFX {
    let at: CGPoint, light: WowLight, gain: Float, streak: Float
    init(_ at: CGPoint, light: WowLight, t0: Double, gain: Float = 1, streak: Float = 0, life: Double = 0.45) {
        self.at = at; self.light = light; self.gain = gain; self.streak = streak
        super.init(t0: t0, life: life)
    }
    override var area: CGRect { CGRect(x: at.x - 420, y: at.y - 90, width: 840, height: 180) }
    override func draw(_ p: WowPass, _ t: Double) {
        let x = t / life, k = Float(WowEase.pulse(x, rise: 0.16))
        p.quad("bloom_f", CGRect(x: at.x - (streak > 0 ? 420 : 120), y: at.y - 90, width: streak > 0 ? 840 : 240, height: 180),
               [V4(Float(at.x), Float(at.y), 6 + 3 * Float(x), 22 + 12 * Float(x)), V4(k * gain, k * streak, 0.13 * k, 0), V4(light.tip, 0), V4(light.body, 0)])
    }
}

/// The screen's rim while you hold the key: light runs down from the notch, your voice travels along it, and when you
/// let go it all rushes back into the orb.
final class WowRim: WowFX {
    let screen: CGRect, light: WowLight
    private var voice = [Float](repeating: 0, count: 128), last = 0.0, now: Float = 0
    /// The newest level (0…1), set from the audio callback.
    var level: Float = 0 { didSet { loudest = max(loudest, level) } }
    private(set) var loudest: Float = 0
    /// A made-up voice (the demo).
    var made: ((Double) -> Float)?
    /// The display's corners: round at the top of a MacBook, square on a monitor.
    var corner: Float = 11
    private(set) var leftAt: Double?, sent = false
    static let back = 0.34
    /// The notch panel, which stays black.
    let panel: CGRect
    init(_ screen: CGRect, panel: CGRect, light: WowLight, t0: Double) {
        self.screen = screen; self.light = light; self.panel = panel
        super.init(t0: t0, life: 3600)
    }
    override var layer: Int { 3 }
    override var area: CGRect { screen }
    func leave(_ at: Double, sent: Bool) {
        guard leftAt == nil else { return }
        leftAt = at; self.sent = sent
        life = at - t0 + (sent ? Self.back + 0.05 : 0.22)
    }
    override func draw(_ p: WowPass, _ t: Double) {
        // Your voice: quick up, slower down, one sample every 1/60 s, the newest at the notch.
        let steps = last == 0 ? 1 : min(16, Int((t - last) * 60))
        if steps > 0 {
            let level = made?(t) ?? self.level
            now += (level - now) * (level > now ? 0.55 : 0.16)
            for _ in 0..<steps { voice.removeLast(); voice.insert(now * now * (3 - 2 * now), at: 0) }
            last = last == 0 ? t : last + Double(steps) / 60
        }
        let H = Double(screen.width + screen.height)
        var front = H * WowEase.inOut(t / 0.55, 2.0) * 1.08, glow = Float(1 - WowEase.smooth(0.42, 0.62, t)) * 0.9, fade: Float = 1
        if let l = leftAt {
            let x = (t0 + t - l) / (sent ? Self.back : 0.22)
            if sent { front = min(front, H) * (1 - WowEase.in(x, 2.1)); glow = 1.5; fade = Float(1 - WowEase.smooth(0.92, 1, x)) }
            else { fade = Float(1 - WowEase.smooth(0, 1, x)) }
        }
        let u = [screen.middleHalf, V4(corner, Float(front), glow, 2300), V4(0.42, 1.0, 1.0, 6), V4(fade, 0.42, 30, 0)] + light.v4 + [panel.middleHalf]
        let w: CGFloat = 230, s = screen
        for r in [CGRect(x: s.minX, y: s.minY, width: s.width, height: w), CGRect(x: s.minX, y: s.maxY - w, width: s.width, height: w),
                  CGRect(x: s.minX, y: s.minY + w, width: w, height: s.height - 2 * w), CGRect(x: s.maxX - w, y: s.minY + w, width: w, height: s.height - 2 * w)] {
            p.quad("rim_f", r, u, floats: voice)
        }
    }
}

/// The line under the notch: what Ollie is up to while nothing else moves. It circles while Ollie thinks, a pulse runs
/// through it at each step, and it swings like a string with Ollie's voice.
final class WowString: WowFX {
    enum Mode { case off, think, work, speak, listen }
    /// The panel's outline from its left end to its right end, and how far along each point is.
    var path: [CGPoint] = []
    var light: WowLight
    private(set) var mode = Mode.off
    private var show: [Mode: Double] = [:], last = 0.0, phase = 0.0, swing = 0.0, veil = 0.0, filled = 0.0
    /// The mic, while you talk.
    var level: Float = 0
    /// What Ollie is saying: how loud, 60 times a second from `voiceAt` on. Empty = the system voice, which can't be
    /// measured ahead; its rhythm is made up.
    var voice: [Float] = [], voiceAt = 0.0
    /// When each step landed.
    var pulses: [Double] = []
    /// A level to show for a moment (the volume, just changed).
    var gauge: (value: Double, at: Double)? { didSet { if oldValue == nil { filled = gauge?.value ?? 0 } } }
    /// Off while the panel it runs along is away or changing size.
    var visible = true
    init(light: WowLight, t0: Double) { self.light = light; super.init(t0: t0, life: .infinity) }
    override var layer: Int { 3 }

    func set(_ m: Mode) { mode = m }
    override var idle: Bool {
        !visible && veil < 0.01 || mode == .off && show.values.allSatisfy { $0 < 0.01 } && pulses.isEmpty && gauge == nil
    }
    private func loudness(_ now: Double) -> Double {
        if mode == .listen { return Double(level) }
        guard mode == .speak else { return 0 }
        if voice.isEmpty { return max(0, 0.42 + 0.36 * sin(now * 14.2) + 0.2 * sin(now * 23.7 + 1)) * (0.7 + 0.3 * sin(now * 2.3)) }
        let i = Int((now - voiceAt) * 60)
        return i >= 0 && i < voice.count ? Double(voice[i]) : 0
    }

    override func draw(_ p: WowPass, _ t: Double) {
        guard path.count > 3 else { return }
        let dt = min(0.05, max(0, t - last)); last = t
        for m in [Mode.think, .work, .speak, .listen] {
            let want = m == mode ? 1.0 : 0, have = show[m] ?? 0
            show[m] = have + (want - have) * (1 - exp(-dt * (want > have ? 9 : 7)))
        }
        pulses.removeAll { p.now - $0 > 0.7 }
        phase += dt
        let loud = loudness(p.now)
        swing += (loud - swing) * (1 - exp(-dt * (loud > swing ? 38 : 13)))
        veil += ((visible ? 1 : 0) - veil) * (1 - exp(-dt * (visible ? 14 : 30)))
        if let g = gauge {
            filled += (g.value - filled) * (1 - exp(-dt * 16))
            if p.now - g.at > 1.4 { gauge = nil }
        }
        let shown = gauge.map { WowEase.smooth(0, 0.1, p.now - $0.at) * (1 - WowEase.smooth(0.95, 1.35, p.now - $0.at)) } ?? 0
        guard veil > 0.004 else { return }

        // Even spacing along the outline.
        var at: [Double] = [0]
        for i in 1..<path.count { at.append(at[i - 1] + Double(hypot(path[i].x - path[i - 1].x, path[i].y - path[i - 1].y))) }
        let len = at.last!, n = 150
        guard len > 10 else { return }
        var j = 0
        var pts: [WowPoint] = []
        pts.reserveCapacity(n)
        let think = show[.think]!, work = show[.work]!, speak = max(show[.speak]!, show[.listen]!)
        // One light going round and round: it leaves one end, runs along and comes back in at the other.
        let lap = (phase / 1.5).truncatingRemainder(dividingBy: 1), run = WowEase.inOut(lap, 1.45) * 1.5 - 0.25
        for i in 0..<n {
            let s = len * Double(i) / Double(n - 1)
            while j < path.count - 2, at[j + 1] < s { j += 1 }
            let f = CGFloat((s - at[j]) / max(0.0001, at[j + 1] - at[j])), a = path[j], b = path[j + 1]
            let x = a.x + (b.x - a.x) * f, y = a.y + (b.y - a.y) * f, tx = b.x - a.x, ty = b.y - a.y, tl = max(0.001, hypot(tx, ty))
            let u = s / len, mid = 1 - abs(2 * u - 1)                     // 0 at both ends, 1 in the middle
            let ends = WowEase.smooth(0, 0.14, mid)
            var k = 0.0
            if think > 0.01 {
                let back = run - u
                k += think * ((back >= 0 ? exp(-back / 0.16) : exp(-pow(back / 0.018, 2))) * 1.1 + 0.10)
            }
            if work > 0.01 {
                let back = run - u
                k += work * ((back >= 0 ? exp(-back / 0.24) : exp(-pow(back / 0.02, 2))) * 0.6 + 0.16)
            }
            if shown > 0 {                                                // full up to the volume, brightest right there
                let d = (u - filled) / 0.022
                k += shown * (0.62 * (1 - WowEase.smooth(filled - 0.012, filled + 0.012, u)) + 0.9 * exp(-d * d))
            }
            for q in pulses where p.now >= q {                            // a step: out from the middle both ways
                let e = (p.now - q) / 0.55, r = WowEase.out(e, 2) * 1.15
                k += exp(-pow((abs(2 * u - 1) - r) / 0.13, 2)) * 1.3 * (1 - WowEase.clamp(e))
            }
            var lift = 0.0
            if speak > 0.01 {
                let wave = 0.5 + 0.5 * (sin(u * 25.1 - phase * 13) * 0.62 + sin(u * 43.7 + phase * 19) * 0.38)
                lift = wave * swing * 9 * pow(WowEase.smooth(0.05, 0.75, mid), 1.4) * speak
                k += speak * (0.30 + 0.95 * swing * (0.35 + 0.65 * mid))
            }
            // Out from the panel: the path runs left to right under it, so its right-hand side points away.
            let nx = -ty / tl, ny = tx / tl
            pts.append(WowPoint(p: V2(Float(x + nx * CGFloat(1.2 + lift)), Float(y + ny * CGFloat(1.2 + lift))), n: V2(Float(nx), Float(ny)),
                                k: Float(k * ends * veil), w: Float(0.75 + 0.35 * min(1, k))))
        }
        p.ribbon(pts, halo: 4.6, shade: 0.32, light, margin: 20, inner: 10)
    }
}

extension CGRect {
    func mix(_ o: CGRect, _ t: Double) -> CGRect {
        let k = CGFloat(t)
        return CGRect(x: minX + (o.minX - minX) * k, y: minY + (o.minY - minY) * k, width: width + (o.width - width) * k, height: height + (o.height - height) * k)
    }
}
