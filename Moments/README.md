# CamFX Moments

A **moment** is a short animation drawn over the virtual camera: fireworks, confetti, a banner, a reaction.
Moments are written in JavaScript and draw with an API modelled on the **HTML Canvas 2D context**.
You trigger a moment from the menu bar (**Moments**), in Settings, with its hotkey, or with an agent.
It runs for its `duration` and then disappears. Several moments can run at once, including copies of the same one.

CamFX has some built-in moments. Your own moments go in:

```
~/Library/Application Support/CamFX/Moments/<moment-id>/
    moment.json   manifest: name, duration, parameters, …
    moment.js     the script
```

CamFX checks this folder every second and reloads a moment when its files change.
Errors show under the moment in **Settings → Moments**.
A folder with the same name as a built-in moment replaces it. To change a built-in moment, copy its folder here first.

## moment.json

```json
{
  "name": "Emoji Rain",
  "description": "One line shown under the name.",
  "duration": 5,
  "hotkey": "E",
  "usesFace": false,
  "text": "🎉 👍",
  "params": [
    { "id": "count", "name": "Amount", "min": 5, "max": 120, "default": 40, "help": "Tooltip." }
  ]
}
```

- `name`: required.
- `duration`: seconds, from 0.1 to 120. Defaults to 4.
- `hotkey`: optional. One letter; ⌃⌥ + that letter triggers the moment. H is already used, and looks win if they claim the same letter.
- `usesFace`: set it to `true` if you use `m.face`. Face detection runs only while such a moment is playing.
- `text`: a default string for `m.text`. The user can change it in Settings, and agents can override it for each trigger.
- `params`: sliders shown in Settings. Their values arrive in `m.params`. `min` defaults to 0, `max` to 1, `default` to `min`.

## moment.js

```js
// Optional. Called once, before the first frame. Set up anything you need on m.
function start(m) {
  m.stars = [];
  for (var i = 0; i < 50; i++) m.stars.push({ x: random(m.width), y: random(m.height) });
}

// Required. Called every frame (30 fps) with a cleared canvas.
// Return false to end early; otherwise the moment ends after `duration`.
function frame(g, t, m) {
  g.fillStyle = 'gold';
  g.globalAlpha = 1 - m.progress;
  for (var i = 0; i < m.stars.length; i++) {
    g.beginPath(); g.arc(m.stars[i].x, m.stars[i].y, 4, 0, Math.PI * 2); g.fill();
  }
}
```

### `m`: this run of the moment

A new `m` is created each time the moment is triggered, and it is the same object on every frame. Store your state on it.

| | |
|---|---|
| `m.width`, `m.height` | canvas size in pixels (1280 × 720) |
| `m.t` | seconds since the trigger, the same as `t` |
| `m.duration` | the manifest's duration |
| `m.progress` | `t / duration`, from 0 to 1 |
| `m.params` | parameter values by id |
| `m.text` | the text (the manifest default, the user's text, or a per-trigger override) |
| `m.face` | `{ x, y, width, height, visible }` in canvas pixels. It is the largest face's box (eyebrows to chin, no hair), smoothed, and only set if `usesFace` is true. `visible` runs from 0 to 1 and fades out when the face is lost. |

### `g`: the canvas

Coordinates are in pixels with the **origin at the top left and y pointing down**, as in HTML canvas.

Supported:
- **Properties:** `fillStyle`, `strokeStyle`, `lineWidth`, `lineCap`, `lineJoin`, `miterLimit`, `globalAlpha`, `globalCompositeOperation`, `font`, `textAlign`, `textBaseline`, `shadowColor`, `shadowBlur`, `shadowOffsetX`, `shadowOffsetY`.
- **State:** `save()` and `restore()`.
- **Transforms:** `translate`, `rotate`, `scale`, `transform`, `setTransform`, `resetTransform`.
- **Paths:** `beginPath`, `moveTo`, `lineTo`, `quadraticCurveTo`, `bezierCurveTo`, `arc`, `ellipse`, `rect`, `roundRect`, `closePath`, `fill(rule?)`, `stroke()`, `clip(rule?)`.
- **Rectangles:** `fillRect` and `strokeRect`.
- **Text:** `fillText`, `strokeText` (with an optional `maxWidth`) and `measureText`, which returns `width` and the ascent and descent.
- **Gradients:** `createLinearGradient`, `createRadialGradient` and `addColorStop`. Gradients work as a `fillStyle` for `fill` and `fillRect`.

Colours:
- `#rgb`, `#rgba`, `#rrggbb` and `#rrggbbaa`
- `rgb()`, `rgba()`, `hsl()` and `hsla()`
- common colour names

Fonts are given as in CSS, for example `'bold 48px sans-serif'` or `"64px 'Marker Felt'"`:
- Generic families work: `sans-serif`, `serif`, `monospace` and `rounded`.
- So does any installed font's family or PostScript name, such as `Chalkboard SE`, `Marker Felt`, `Impact` or `Futura`.
- Emoji draw in colour.

Differences from HTML canvas:
- The canvas is cleared for you every frame, and `clearRect` does nothing.
- `drawImage`, `getImageData`, line dashes and `arcTo` aren't available.
- Gradients can't be used for strokes or text: those use the first stop's colour.
- Everything you draw goes over the video, so `'destination-out'` punches holes that show black.

### Helpers

| | |
|---|---|
| `random()`, `random(max)`, `random(min, max)`, `random(array)` | a random number, or a random element of an array |
| `clamp(x, lo, hi)`, `lerp(a, b, k)` | |
| `ease.inQuad`, `outQuad`, `inOutQuad`, `outCubic`, `outBack`, `outElastic` | easing functions, from 0…1 to 0…1 |

### Tips

- A frame has about 33 ms for everything, including the camera and segmentation, so keep `frame()` under about 10 ms.
  - A few thousand shapes per frame is fine.
  - A moment that takes over 30 ms per frame for 10 frames is stopped.
  - A single call that runs for 0.5 s is aborted.
- Fade with `globalAlpha` instead of building a new colour string every frame.
- Set `font` once per frame, and use `scale()` for size changes instead of many different font sizes.
- For text in front of the person, add a shadow or an outline (`strokeText`) so it stays readable on any background.
- People in a call see the camera un-mirrored, so text reads correctly for them.
- Script errors are reported as `moment.js:<line>`.
