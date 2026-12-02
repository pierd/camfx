// Retro CRT: barrel distortion, RGB fringing, scanlines, shadow mask, noise, vignette.

float4 look(thread const CamFX& fx, constant Params& p) {
    // Barrel distortion around the centre.
    float2 c = fx.uv * 2.0 - 1.0;
    c *= 1.0 + p.curvature * 0.12 * dot(c, c);
    float2 uv = c * 0.5 + 0.5;
    if (any(uv < 0.0) || any(uv > 1.0)) return float4(0, 0, 0, 1);

    // Red and blue sampled slightly apart.
    float shift = p.aberration * 0.006 * length(c);
    float3 col = float3(fx.frame(uv + float2(shift, 0)).r, fx.frame(uv).g, fx.frame(uv - float2(shift, 0)).b);

    // Scanlines and an aperture-grille shadow mask.
    float line = 0.5 + 0.5 * sin(uv.y * fx.resolution.y * 3.14159);
    col *= mix(1.0, 0.6 + 0.4 * line, p.scanlines);
    int sub = int(fx.pixel().x) % 3;
    float3 grille = float3(sub == 0, sub == 1, sub == 2) * 0.35 + 0.8;
    col *= mix(float3(1.0), grille, p.scanlines * 0.6);
    col *= 1.0 + 0.15 * p.scanlines;

    // A brighter bar rolling down the screen, and static.
    float bar = smoothstep(0.0, 0.06, 0.06 - abs(fract(uv.y - fx.time * 0.12) - 0.5));
    col += bar * 0.06;
    col += (fx_hash(fx.pixel() + fract(fx.time * 7.13) * 400.0) - 0.5) * p.noise * 0.18;

    // Rounded-corner vignette.
    float2 edge = smoothstep(float2(0.0), float2(0.04), uv) * smoothstep(float2(0.0), float2(0.04), 1.0 - uv);
    col *= edge.x * edge.y * (1.0 - 0.25 * dot(c, c));
    return float4(col, 1.0);
}
