// This Is Fine: you sit calmly in a cartoon room that is on fire.
// Flat colours with ink outlines; the fire animates "on twos" (12 fps) like hand-drawn animation.
// The scene is drawn in units where the frame is `aspect` wide and 1 high; shapes are measured in pixels for outlines.

constant float3 INK = float3(0.17, 0.08, 0.05);

float sd_box(float2 p, float2 center, float2 hs) {
    float2 d = abs(p - center) - hs;
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
}

// Paints `color` where d < 0 (d in pixels) with an `ink`-pixel outline around it.
float3 paint(float3 col, float3 color, float d, float ink) {
    col = mix(col, INK, smoothstep(0.75, -0.75, d - ink));
    return mix(col, color, smoothstep(0.75, -0.75, d));
}

// Converts an implicit function (inside where f > 0) to an approximate signed pixel distance (negative inside).
float to_pixels(float f) {
    return -f / max(fwidth(f), 1e-5);
}

// Height (0…1) of a row of pointed flame tongues at x, each with its own size, sway and flicker.
float tongues(float x, float t, float seed, float count) {
    float xs = x * count + seed;
    float cell = floor(xs);
    float h = 0.0;
    for (int k = -1; k <= 1; k++) {
        float c = cell + float(k);
        float r = fx_hash(float2(c, seed));
        float center = c + 0.5 + 0.22 * sin(t * 2.3 + r * 6.28);
        float width = 0.55 + 0.35 * r;
        float d = abs(xs - center) / width;
        float flicker = 0.8 + 0.2 * sin(t * (5.0 + 3.0 * r) + r * 20.0);
        // Concave sides closing into a tip, like a drawn flame (a lower power gives sharper tips).
        h = max(h, (0.5 + 0.5 * r) * flicker * saturate(1.0 - pow(d, 0.72)));
    }
    return h;
}

// A row of cartoon fire up to `height`: outlined red-orange body, orange middle, yellow core.
float3 cartoon_fire(float3 col, float2 s, float t, float height, float count, float seed, float ink) {
    if (height <= 0.002) return col;
    // Tips lean and lick sideways more the higher up they are.
    float x = s.x + (0.25 / count) * sin(s.y / height * 4.0 - t * 6.0 + seed) * saturate(s.y / height);
    float outer = height * (0.15 + 1.0 * tongues(x, t, seed, count)) - s.y;
    float mid = height * (0.08 + 0.7 * tongues(x + 0.4 / count, t * 1.1, seed + 3.1, count * 1.2)) - s.y;
    float core = height * (0.03 + 0.4 * tongues(x - 0.3 / count, t * 1.2, seed + 7.7, count * 1.5)) - s.y;
    col = paint(col, float3(0.91, 0.29, 0.08), to_pixels(outer), ink);
    col = mix(col, float3(0.99, 0.57, 0.10), smoothstep(-0.75, 0.75, -to_pixels(mid)));
    col = mix(col, float3(1.00, 0.86, 0.32), smoothstep(-0.75, 0.75, -to_pixels(core)));
    return col;
}

float3 draw_door(float3 col, float2 s, float px) {
    float2 c = float2(0.36, 0.45);
    col = paint(col, float3(0.66, 0.42, 0.20), sd_box(s, c, float2(0.23, 0.37)) * px, 3.0);   // frame
    col = paint(col, float3(0.56, 0.31, 0.13), sd_box(s, c - float2(0.0, 0.015), float2(0.19, 0.345)) * px, 2.0);
    col = paint(col, float3(0.49, 0.26, 0.11), sd_box(s, c + float2(0.0, 0.16), float2(0.13, 0.12)) * px, 1.5);  // panels
    col = paint(col, float3(0.49, 0.26, 0.11), sd_box(s, c - float2(0.0, 0.17), float2(0.13, 0.12)) * px, 1.5);
    col = paint(col, float3(0.97, 0.77, 0.30), (length(s - float2(0.505, 0.43)) - 0.018) * px, 2.0);           // knob
    return col;
}

float3 draw_picture(float3 col, float2 s, float px) {
    float2 c = float2(1.38, 0.64);
    col = paint(col, float3(0.42, 0.22, 0.10), sd_box(s, c, float2(0.19, 0.13)) * px, 3.0);  // frame
    float inner = sd_box(s, c, float2(0.16, 0.10));
    if (inner < 0.0) {
        // A little landscape: sky, sun, hill.
        float3 art = mix(float3(0.62, 0.84, 0.95), float3(0.86, 0.94, 1.0), saturate((s.y - c.y + 0.1) / 0.2));
        art = paint(art, float3(1.0, 0.85, 0.35), (length(s - c - float2(0.08, 0.045)) - 0.03) * px, 1.5);
        art = paint(art, float3(0.42, 0.70, 0.32), (length(s - c - float2(-0.06, -0.26)) - 0.24) * px, 1.5);
        col = art;
    }
    col = mix(col, INK, smoothstep(0.75, -0.75, abs(inner * px) - 1.5));
    return col;
}

float4 look(thread const CamFX& fx, constant Params& p) {
    float2 uv = fx.uv;
    float2 s = float2(uv.x * fx.aspect, uv.y);
    float px = fx.resolution.y;
    // Fire animates at 12 fps; it grows in over the first seconds after the look is turned on.
    float t = floor(fx.time * 12.0) / 12.0 * p.speed;
    float rise = smoothstep(0.0, 2.0, fx.time);
    float flicker = 0.96 + 0.04 * sin(t * 9.0) * sin(t * 5.3);

    // --- Room: mustard wall, wooden floor with a skirting board, door, picture.
    float3 col = mix(float3(0.95, 0.70, 0.28), float3(0.88, 0.58, 0.22), smoothstep(0.3, 1.0, uv.y)) * flicker;
    col = paint(col, float3(0.74, 0.47, 0.22), (s.y - 0.12) * px, 2.5);   // skirting
    col = paint(col, float3(0.62, 0.35, 0.15), (s.y - 0.09) * px, 2.0);   // floor
    col = draw_door(col, s, px);
    col = draw_picture(col, s, px);

    // --- Fire along the wall: taller in places, climbing the door.
    float backHeight = p.height * rise * (0.45 + 0.75 * fx_noise(float2(s.x * 1.4, 4.2)));
    col = cartoon_fire(col, s, t, backHeight, 6.0, 1.0, 2.5);

    // --- Smoke under the ceiling: a scalloped band of puffs drifting sideways.
    float smoke = p.smoke * rise;
    if (smoke > 0.01) {
        float base = 1.0 - smoke * 0.3;
        float puff = fract(s.x * 6.0 + t * 0.12) * 2.0 - 1.0;
        float bump = sqrt(saturate(1.0 - puff * puff)) * 0.04 * smoke;
        col = paint(col, float3(0.37, 0.35, 0.35), ((base - bump) - s.y) * px, 2.5);
        float puff2 = fract(s.x * 4.3 - t * 0.08 + 0.4) * 2.0 - 1.0;
        float bump2 = sqrt(saturate(1.0 - puff2 * puff2)) * 0.035 * smoke;
        col = mix(col, float3(0.27, 0.25, 0.26), smoothstep(0.75, -0.75, ((base + 0.08 * smoke - bump2) - s.y) * px));
    }

    // --- You, warmly lit by the fire, with an ink outline so you fit in.
    float m = fx.mask();
    float3 person = fx.camera().rgb;
    float glow = p.glow * rise;
    person *= mix(float3(1.0), float3(1.2, 0.98, 0.78) * flicker, glow);
    person += glow * 0.12 * float3(1.0, 0.4, 0.08) * smoothstep(0.6, 0.0, uv.y);
    col = mix(col, person, m);
    if (p.outline > 0.01) {
        float grown = m;
        for (int i = 0; i < 8; i++) {
            float a = float(i) * 0.785398;
            grown = max(grown, fx.mask(uv + float2(cos(a), sin(a)) * fx.texel() * 3.5));
        }
        col = mix(col, INK, saturate((grown - m) * 1.5) * p.outline);
    }

    // --- Fire in front of you: bigger tongues.
    col = cartoon_fire(col, s, t * 1.15, p.foreground * rise, 3.6, 37.0, 3.0);

    return float4(col, 1.0);
}
