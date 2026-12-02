// Thermal camera: brightness + person mask → heat → iron-bow palette.

float3 ironbow(float t) {
    t = saturate(t);
    const float3 stops[6] = {
        float3(0.02, 0.01, 0.10), float3(0.30, 0.02, 0.55), float3(0.80, 0.10, 0.45),
        float3(0.98, 0.45, 0.05), float3(1.00, 0.85, 0.20), float3(1.00, 1.00, 0.90)
    };
    float x = t * 5.0;
    int i = min(int(x), 4);
    return mix(stops[i], stops[i + 1], x - float(i));
}

float4 look(thread const CamFX& fx, constant Params& p) {
    // Blur slightly: thermal sensors are low-res.
    float l = 0.0;
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++)
            l += fx_luma(fx.frame(fx.uv + float2(x, y) * fx.texel() * 2.5).rgb);
    l /= 9.0;

    float m = fx.mask();
    float heat = l * 0.55 * (1.0 - p.personHeat * 0.5) + m * p.personHeat * 0.75;
    heat += (fx_noise(fx.uv * 6.0 + fx.time * 0.3) - 0.5) * 0.06;
    heat = (heat - 0.35) * p.contrast + 0.35;
    float3 col = ironbow(heat);
    col += (fx_hash(fx.pixel() + fract(fx.time) * 97.0) - 0.5) * 0.04;
    return float4(col, 1.0);
}
