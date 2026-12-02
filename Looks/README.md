# CamFX Looks

A **look** is a Metal fragment shader that CamFX runs over every frame of the virtual camera.
Looks can be switched on and off from the menu bar (**Looks**), in Settings, or with a hotkey.
Several can be on at once. They run in the order they were turned on, and each one reads the previous one's output.

CamFX has some built-in looks. Your own looks go in:

```
~/Library/Application Support/CamFX/Looks/<look-id>/
    look.json    manifest: name, parameters, …
    look.metal   the shader
```

CamFX checks this folder every second. When a file changes, it recompiles that look straight away.
If the shader doesn't compile, the error shows under the look in **Settings → Looks**, and the last version that worked keeps running.
A folder with the same name as a built-in look replaces it. To change a built-in look, copy its folder here first.

## look.json

```json
{
  "name": "This Is Fine",
  "description": "One line shown under the name.",
  "hotkey": "T",
  "usesMask": true,
  "usesFace": true,
  "text": "This is fine.",
  "params": [
    { "id": "height", "name": "Flame height", "min": 0.1, "max": 1.2, "default": 0.7, "help": "Tooltip." }
  ]
}
```

- `name`: required.
- `hotkey`: optional. One letter; ⌃⌥ + that letter toggles the look. C, F and H are already used.
- `usesMask`: whether the look needs the person mask. Defaults to `true`. Set it to `false` if you don't call `fx.mask()`: this skips person segmentation when no background is set.
- `usesFace`: whether the look uses `fx.face`. Defaults to `false`. Face detection costs a little each frame, so only turn it on if you need it.
- `text`: text the look can draw (`fx.text`). Use `\n` for line breaks. The user can change it in Settings, and agents with `set_look`.
- `textFont`: PostScript name of the font for `text`, such as `"MarkerFelt-Wide"`. Defaults to `"ChalkboardSE-Bold"`.
- `params`: sliders shown in Settings. Each one becomes a `float` field of `Params`. `id` must be a valid identifier. `min` defaults to 0, `max` to 1, `default` to `min`.

## look.metal

Define this function:

```metal
float4 look(thread const CamFX& fx, constant Params& p) {
    return fx.frame();          // pass-through
}
```

Return the output colour (RGB, 0…1, sRGB-encoded like the inputs). Alpha is ignored. Values are clamped.
`Params` is generated from the manifest: `p.height` and so on.

### What `fx` gives you

| | |
|---|---|
| `fx.uv` | position, 0…1, **origin bottom-left** (y up, like Shadertoy) |
| `fx.resolution` | output size in pixels (1280×720) |
| `fx.aspect` | width / height |
| `fx.time` | seconds since this look was turned on. Use it to animate an intro. |
| `fx.frame(uv)` / `fx.frame()` | the frame so far: the camera with the chosen background (blur, image, screen…) and the output of earlier looks |
| `fx.camera(uv)` / `fx.camera()` | the plain camera image, full frame, with no background replacement |
| `fx.mask(uv)` / `fx.mask()` | person mask, 0 (background) … 1 (person), full frame, aligned with `fx.camera`. It is 0 everywhere if `usesMask` is false. |
| `fx.face` | `float4(x, y, width, height)`: the largest face's box in uv units (x, y = bottom-left corner), smoothed so it doesn't jitter. It covers roughly eyebrows to chin, without hair. Needs `usesFace`. |
| `fx.faceVisible` | 0…1. It fades to 1 while a face is tracked and to 0 about a second after it's lost. Multiply anything attached to the face by it. |
| `fx.text(p)` | coverage (0…1) of the look's `text`. `p` runs 0…1 across the text box (y up), and the result is 0 outside it. |
| `fx.textAspect` | width / height of the text box. Scale your box with it so the text isn't stretched. |
| `fx.pixel()` | `uv * resolution` |
| `fx.texel()` | size of one pixel in uv units |

Coordinates outside 0…1 clamp to the edge.
To replace the background, mix `fx.camera()` over your own background using `fx.mask()`.
`fx.frame()` may already have the person shrunk into a corner (presenter layouts), while `camera` and `mask` are always full frame.

### Helpers

| | |
|---|---|
| `fx_hash(float2) → float` | pseudo-random 0…1 |
| `fx_hash2(float2) → float2` | two pseudo-random values |
| `fx_noise(float2) → float` | smooth value noise, 0…1 |
| `fx_fbm(float2, int octaves = 5) → float` | fractal noise, roughly 0…1 |
| `fx_hsv2rgb(float3) → float3` | HSV (all 0…1) to RGB |
| `fx_luma(float3) → float` | brightness |

The full Metal standard library is available (`using namespace metal`).

### Tips

- Keep it fast. A frame has about 33 ms, shared with the camera, segmentation and everything else. A look that takes more than 40 ms of GPU time per frame for a while is switched off automatically. Loops of a few dozen texture samples per pixel are fine.
- Names starting with `fx_`, `camfx_` or `CamFX` are reserved.
- Compiler errors refer to `look.metal:<line>:<column>`.
- People see your camera un-mirrored, so text drawn by a shader reads correctly for them.
