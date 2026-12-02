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

// Approximate signed distance to an ellipse with radii r.
float sd_ellipse(float2 p, float2 r) {
    float k0 = length(p / r);
    float k1 = length(p / (r * r));
    return k0 * (k0 - 1.0) / max(k1, 1e-5);
}

float sd_triangle(float2 p, float2 p0, float2 p1, float2 p2) {
    float2 e0 = p1 - p0, e1 = p2 - p1, e2 = p0 - p2;
    float2 v0 = p - p0, v1 = p - p1, v2 = p - p2;
    float2 pq0 = v0 - e0 * saturate(dot(v0, e0) / dot(e0, e0));
    float2 pq1 = v1 - e1 * saturate(dot(v1, e1) / dot(e1, e1));
    float2 pq2 = v2 - e2 * saturate(dot(v2, e2) / dot(e2, e2));
    float sg = sign(e0.x * e2.y - e0.y * e2.x);
    float2 d = min(min(float2(dot(pq0, pq0), sg * (v0.x * e0.y - v0.y * e0.x)),
                       float2(dot(pq1, pq1), sg * (v1.x * e1.y - v1.y * e1.x))),
                       float2(dot(pq2, pq2), sg * (v2.x * e2.y - v2.y * e2.x)));
    return -sqrt(d.x) * sign(d.y);
}

// A speech bubble beside the head with its tail pointing at it, popping in after the fire starts.
float3 draw_bubble(float3 col, thread const CamFX& fx, float2 s, float px, float size) {
    float pop = saturate((fx.time - 1.6) / 0.35);
    pop = pop < 1.0 ? pop * (1.0 + 0.7 * sin(pop * 3.14159)) : 1.0;   // overshoot, then settle
    float scale = pop * smoothstep(0.0, 1.0, fx.faceVisible);
    if (scale < 0.01 || size < 0.01) return col;

    float2 headTop = float2((fx.face.x + fx.face.z * 0.5) * fx.aspect, fx.face.y + fx.face.w);
    float faceWidth = fx.face.z * fx.aspect;
    float2 radius = float2(0.12 + 0.28 * size, 0.0);
    radius.y = radius.x * 0.52;
    // Beside the head: on the right unless you're well right of centre. When it changes sides it arcs
    // over the top of your head rather than sliding through it.
    float side = clamp((fx.aspect * 0.5 + 0.25 - headTop.x) * 25.0, -1.0, 1.0);
    float across = 1.0 - abs(side);
    // Vision's face box stops at the eyebrows and is narrower than the head with hair, so keep well clear of it.
    float2 center = headTop + float2(side * (faceWidth * 0.8 + radius.x * 0.95),
                                     radius.y * 0.75 + fx.face.w * 0.15 + across * (radius.y + fx.face.w * 0.35));
    center.x = clamp(center.x, radius.x + 0.03, fx.aspect - radius.x - 0.03);
    center.y = clamp(center.y, radius.y + 0.03, 1.0 - radius.y - 0.03);

    // Work in the bubble's own (unscaled) space so it can pop from its tail.
    float2 tip = float2(headTop.x + side * faceWidth * 0.68, fx.face.y + fx.face.w * 0.7);
    float2 q = (s - tip) / scale + tip;
    float2 tailBase = center + float2(-side * radius.x * 0.4, -radius.y * 0.45);
    float d = min(sd_ellipse(q - center, radius),
                  sd_triangle(q, tailBase - float2(0.03, 0.0), tailBase + float2(0.03, 0.0), tip));
    col = paint(col, float3(1.0, 1.0, 0.98), d * scale * px, 3.0);

    // The text, as large as fits inside the bubble.
    float2 box = float2(radius.x * 1.4, radius.x * 1.4 / max(fx.textAspect, 0.1));
    if (box.y > radius.y * 1.05) box = float2(radius.y * 1.05 * fx.textAspect, radius.y * 1.05);
    float coverage = fx.text((q - center + box * 0.5) / box);
    return mix(col, INK, coverage * step(d, 0.0));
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

    // --- "This is fine." (text set in Settings).
    col = draw_bubble(col, fx, s, px, p.bubble);

    return float4(col, 1.0);
}
