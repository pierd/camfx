# CamFX

A personal macOS virtual camera. It lives in the menu bar and adds a **“CamFX Camera”** to the system camera list.
Pick that camera in Zoom, Meet, FaceTime and other video apps to get:

- **Background replacement**: original, blur, image, or a **live screen share** of a whole display or a single app window. In the small presenter layouts you appear in a corner over it.
- **Callouts**: big banners in front of you (“TOO LOW LEVEL”, “+1”, “BRB ☕️”…). You can edit them in Settings and toggle them from anywhere with **⌃⌥1…9**. **⌃⌥0** opens a callout picker: click any saved callout (or press ⌘1…9), or type a one-off callout, pick its colour and press Enter. **⌃⌥H** hides the current one.
- **Moments**: short animations over the video: 🎆 fireworks (**⌃⌥F**), 🎉 confetti (**⌃⌥C**) and emoji rain (**⌃⌥E**). You can write your own in JavaScript, or have an agent write them.
- **Looks**: live shader looks you switch on and off: 🔥 **This Is Fine** (**⌃⌥T**, flames behind and in front of you), Retro CRT, Neon Outline, Thermal Camera, Comic Book. You can write your own, or have an agent write them (see below).
- **Name banner**: a lower-third with your name and title.

## Looks

A look is a Metal fragment shader that runs over every frame.
It can use the camera image, the composited frame and the person mask.
Built-in looks live in [`Looks/`](Looks). Your own looks go in `~/Library/Application Support/CamFX/Looks/<id>/`, as a `look.json` and a `look.metal`.
CamFX reloads a look as soon as you save it, and compile errors show in **Settings → Looks**.
[`Looks/README.md`](Looks/README.md) describes the shader API.

## Moments

A moment is a short JavaScript animation that draws with an API modelled on the HTML Canvas 2D context.
It runs in JavaScriptCore, and its drawing commands are replayed onto the frame with Core Graphics.
Built-in moments live in [`Moments/`](Moments). Your own moments go in `~/Library/Application Support/CamFX/Moments/<id>/`, as a `moment.json` and a `moment.js`.
CamFX reloads a moment as soon as you save it.
[`Moments/README.md`](Moments/README.md) describes the API.

## Agents (MCP)

CamFX runs an [MCP](https://modelcontextprotocol.io) server so an agent like Claude Code can write looks and moments, switch and trigger them, and tune their sliders.
It can check its work with offscreen **previews** of moments (nothing shows on your camera), and with **snapshots** of the live output.
It listens on `127.0.0.1:52741` only and needs a bearer token.
In **Settings → Agents**, click **Copy Claude Code Setup Command** and run the copied command in a terminal. It looks like this:

```sh
claude mcp add --transport http camfx http://127.0.0.1:52741/mcp --header "Authorization: Bearer <token>"
```

Then ask, for example: *“make me an underwater look with bubbles and caustics”* or *“make a mic-drop moment”*.
Snapshots show the agent your real camera output. If nothing else is using the camera, it switches on for a few seconds.

## How it works

```
 physical camera ──► CamFX.app (menu bar) ─────────────────────────► CoreMediaIO camera extension ──► Zoom / Meet / …
                     AVCapture → Vision person segmentation           (system extension, "CamFX Camera")
 screen ──(SCK)───►  → Core Image compositing → Metal looks
                     → CG overlays ─────────────────── sink ─► source stream
```

- `Extension/` is a CoreMediaIO **Camera Extension** (macOS 12.3+). It provides one device with a *source* stream (what apps see) and a *sink* stream (what the app writes into). If no frames arrive, it shows a placeholder.
- `App/` is the menu bar app. The real camera runs **only while an app is using CamFX Camera**, or while the preview window is open. The extension reports its client count through a custom CMIO property.
- `Shared/` holds constants used by both.
- `Config/` holds the build settings you may want to change (team ID, bundle identifier).

## Build & install

Requirements: Xcode, `brew install xcodegen`, and an Apple Developer team. System extensions need a paid membership.

### Using your own Apple Developer account

The defaults in `Config/CamFX.xcconfig` are set to the author's team, so signing fails for anyone else.
Don't edit that file. Create a git-ignored override instead:

```sh
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Then set your own values in it:

```
DEVELOPMENT_TEAM = ABCDE12345      // your Team ID: developer.apple.com → Account → Membership details
CAMFX_BUNDLE_ID = com.example.camfx
```

The camera extension's ID (`<bundle id>.extension`) and the app group are derived from `CAMFX_BUNDLE_ID`.
Pick a bundle ID you own: Apple won't issue signing profiles for an ID registered to another team.

### Building

```sh
make install    # registers this Mac with your team if needed, generates the Xcode project, builds, copies to /Applications, launches
```

On first launch:
1. macOS asks you to allow the system extension. Go to **System Settings → General → Login Items & Extensions → Camera Extensions** and turn on CamFX.
2. Allow **Camera** access. Allow **Screen Recording** too if you use the screen background.
3. In your video app, choose **CamFX Camera**.

The extension's build number is a hash of its sources, so `make install` only replaces the camera extension when its code changed. Replacing a running camera extension is flaky on macOS; if the camera disappears after an update, run `make force-install` or reboot.
If the camera seems stuck on an old version, quit the video app and reopen it.

Other targets: `make logs` (streams the app and extension logs), `make clean`.

## Notes

- Video apps mirror *your own* self-view, so text appears reversed there. Other people see it the right way round. Leave “Mirror output” off.
- Hotkeys use Carbon `RegisterEventHotKey`, so no Accessibility permission is needed.
- To uninstall: menu → **Virtual Camera → Uninstall**, quit, then delete `/Applications/CamFX.app`.

## License

[MIT](LICENSE)
