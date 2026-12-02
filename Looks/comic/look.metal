// Comic book: Sobel edges in ink, posterised colour, halftone dots in the shadows.

float4 look(thread const CamFX& fx, constant Params& p) {
    float2 t = fx.texel() * 1.5;
    float s[9];
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++)
            s[(y + 1) * 3 + (x + 1)] = fx_luma(fx.frame(fx.uv + float2(x, y) * t).rgb);
    float gx = (s[2] + 2.0 * s[5] + s[8]) - (s[0] + 2.0 * s[3] + s[6]);
    float gy = (s[6] + 2.0 * s[7] + s[8]) - (s[0] + 2.0 * s[1] + s[2]);
    float edge = smoothstep(0.25, 0.6, length(float2(gx, gy)));

    // Posterise, keeping colours punchy.
    float3 col = fx.frame().rgb;
    float levels = max(p.levels, 2.0);
    float l = max(fx_luma(col), 0.02);
    float stepped = max(floor(l * levels + 0.5) / levels, 0.5 / levels);
    col = col * (stepped / l);
    col = mix(float3(stepped), col, 1.3);

    // Halftone dots on a rotated grid, bigger where it's darker.
    float2 px = fx.pixel();
    float2 r = float2(px.x * 0.7071 - px.y * 0.7071, px.x * 0.7071 + px.y * 0.7071) / 7.0;
    float dist = length(fract(r) - 0.5);
    float radius = sqrt(saturate(1.0 - fx_luma(fx.frame().rgb))) * 0.55;
    float dot_ = 1.0 - smoothstep(radius - 0.08, radius, dist);
    col *= 1.0 - dot_ * p.halftone * 0.45;

    col = mix(col, float3(0.05, 0.04, 0.08), edge * p.edges);
    return float4(col, 1.0);
}
