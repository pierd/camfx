// Neon Outline: a line along the person mask's edge, with a soft glow outside it.

float4 look(thread const CamFX& fx, constant Params& p) {
    float m = fx.mask();
    float2 step = fx.texel() * p.width;

    // Dilate / erode the mask with a ring of samples: their difference is a band along the edge.
    float grown = m, shrunk = m, glow = 0.0;
    for (int i = 0; i < 12; i++) {
        float a = float(i) * (6.28318 / 12.0);
        float2 dir = float2(cos(a), sin(a));
        float s = fx.mask(fx.uv + dir * step);
        grown = max(grown, s);
        shrunk = min(shrunk, s);
        // Wider rings for the glow.
        glow += fx.mask(fx.uv + dir * step * 3.0) + fx.mask(fx.uv + dir * step * 6.0);
    }
    float line = smoothstep(0.3, 0.8, grown - shrunk);
    glow = saturate(glow / 24.0 - m) * p.glow;

    float hue = fract(fx.time * p.hueSpeed * 0.15 + fx.uv.y * 0.35 + fx.uv.x * 0.15);
    float3 neon = fx_hsv2rgb(float3(hue, 0.85, 1.0));

    float3 base = fx.frame().rgb;
    base *= mix(1.0 - p.dim, 1.0, m);
    float3 col = base + neon * glow * 1.6;
    col = mix(col, neon + 0.35, line);
    return float4(col, 1.0);
}
