# Screenmigo

Screenmigo turns a tablet, phone or old laptop into an extra display for your Mac. macOS sees it
as a real second monitor: drag windows onto it, arrange it in Displays settings, and use it with
touch or a pen.

Nothing needs installing on the other device. Screenmigo serves a web page, so anything with a
modern browser works as a screen, including:
- Android tablets such as Samsung Galaxy Tabs (Chrome or Samsung Internet)
- iPads
- Android phones
- Fire tablets
- Chromebooks
- old laptops

## Features

- **A real extended display.** Use it alongside your Mac's screen, or mirror the main display instead.
- **Two ways to connect:**
  - Wi‑Fi, set up by scanning a QR code.
  - USB, for Android devices: lowest delay, and the device charges while you use it.
- **Touch, pen and mouse control.** Click, drag, right-click and scroll on the Mac from the other device.
- **Smooth video.** Hardware H.264 runs at up to 60 fps, and the picture sharpens when the screen goes still.
- **Several screens at once.** Up to four, each with its own size and position.

## Requirements

- **Your Mac:** macOS 12 Monterey or later, Apple Silicon or Intel.
- **Your screen:** any tablet, phone or computer with a modern web browser, on the same Wi‑Fi
  network as the Mac, or an Android device with a USB cable.

## Install

There's no ready-made download yet, so you build Screenmigo yourself; it takes about a minute.
You don't need Xcode, only Apple's free command line tools. Run these in Terminal:

```sh
xcode-select --install          # once, if you don't already have the command line tools
git clone https://github.com/DeanTerrizzi/Screenmigo.git
cd Screenmigo
./build.sh --install --run      # builds Screenmigo, copies it to Applications and opens it
```

`./build.sh` on its own builds `build/Screenmigo.app` without installing it. The script calls
Apple's compilers directly, because `swift build` doesn't work on every command-line-tools
install. `Package.swift` is there for anyone who prefers to open the project in Xcode.

## First launch

Screenmigo needs two macOS permissions. Its window walks you through both.

1. **Screen Recording: required.** This is how Screenmigo sends the extra display to your screen.
   1. Click **Allow…**.
   2. Turn Screenmigo on in the Screen Recording list. On macOS 13 and later that's in
      System Settings → Privacy & Security; on macOS 12 it's in System Preferences → Security &
      Privacy → Privacy, and you click the padlock first.
   3. Let macOS reopen Screenmigo when it asks.
2. **Accessibility: optional.** Turn this on in the Accessibility list, next to Screen Recording,
   if you want to control the Mac by touching the other screen.

> Screenmigo is signed "ad hoc" rather than with an Apple developer certificate. macOS ties these
> permissions to one exact build, so each time you rebuild you need to grant them again: select
> Screenmigo in each list, remove it with **–**, then add it back with **+**. Normal relaunches
> don't need this.

If macOS asks whether Screenmigo may accept incoming network connections, click **Allow**.
Otherwise other devices can't reach it.

## Connect a screen

### Over Wi‑Fi (any device)

1. Put the device on the same Wi‑Fi network as the Mac.
2. Scan the QR code in Screenmigo with the device's camera. You can also type the address
   Screenmigo shows, e.g. `http://192.168.1.20:7070`, into its browser. A typed address asks for
   your OK on the Mac the first time.
3. Tap **Start full screen**.
4. For the sharpest, smoothest picture, tap **Switch to HD mode**. The browser will warn that the
   connection isn't private. That's because Screenmigo encrypts with its own certificate, which
   browsers can't check against a public authority. Tap **Advanced → Proceed**. The browser
   remembers this for a while, then asks again.

**Why HD mode helps:** browsers only allow hardware video decoding on secure (HTTPS) pages. The
plain address still works everywhere, but it sends a stream of JPEG images instead. That needs
far more Wi‑Fi bandwidth, so the frame rate drops on busy networks.

### Over USB (Android only)

USB gives the lowest delay and charges the device while you use it.

1. On the device, turn on USB debugging:
   1. Open Settings → About tablet (or About phone) → Software information.
   2. Tap **Build number** seven times.
   3. Go to Settings → Developer options and turn on **USB debugging**.
2. In Screenmigo, click **Download Android USB tools**, about 15 MB from Google. Alternatively,
   run `brew install android-platform-tools`.
3. Plug the device into the Mac with a cable that carries data, then tap **Allow** on the device.
4. Click **Open on tablet** in Screenmigo, or open `http://localhost:7070` in Chrome on the device.

Over USB the page counts as secure, so you get hardware decoding without the certificate step.

## Using it

**Arranging the screen**
- The screen appears in Displays settings like any monitor.
- Screenmigo puts it to the right of your main display. To change that, use **Position** in the
  app, or drag it in Displays settings and choose **Manual**.

**Size:** choose **Larger text**, **Default**, **More space** or **Most space**, in the app or
from the screen's own menu.

**Touch and pen gestures:**

| On the screen                   | On the Mac                        |
|---------------------------------|-----------------------------------|
| Tap                             | Click (tap twice to double-click) |
| Drag with one finger            | Click and drag                    |
| Long-press or two-finger tap    | Right-click                       |
| Two-finger drag                 | Scroll, with momentum             |
| Three-finger tap                | Open the Screenmigo menu          |
| Pen (S Pen, Apple Pencil…)      | Pointer with pressure. Hovering moves the pointer, where the device supports it. The side button right-clicks. |

A mouse plugged into the device works too.

**Menus**
- On the screen, the **•••** button in the corner opens a menu with:
  - display size
  - full screen
  - live stats: frame rate, bitrate and latency
  - HD mode
  - **Disconnect**
- On the Mac, the menu-bar icon lists connected screens and can disconnect them.

**Dropped connections:** if the connection drops (a Wi‑Fi blip, a page reload, or the Mac app
restarting), the screen reconnects by itself. Your windows stay on it for 20 seconds while it
does.

## Troubleshooting

- **The screen can't reach the Mac:**
  - Check both are on the same network. Guest networks often isolate devices from each other.
  - Allow incoming connections if macOS asks.
  - If the app lists other addresses, try one of those.
- **Black screen, or "allow Screen Recording":** grant Screen Recording (see
  [First launch](#first-launch)) and reopen Screenmigo. If you rebuilt it, remove the old entry
  and add it again.
- **Touch does nothing:** grant Accessibility.
- **The screen turns itself off:**
  - HD mode and USB keep the device awake automatically.
  - On the plain Wi‑Fi address Screenmigo tries a workaround. If the device still dims, raise its
    screen timeout.
- **Choppy over Wi‑Fi:** use HD mode or USB, prefer 5 GHz Wi‑Fi, or set **Quality** to
  **Balanced**.
- **Glitches or a blank picture in an unusual browser:** if the browser's video decoder fails
  three times, the page switches to JPEG mode by itself. Add `?codec=jpeg` to the address to force
  it.

## Compatibility and known limitations

- **What's been tested:** development and testing happened on macOS 12 on Apple Silicon. The Intel
  build compiles and runs under Rosetta, but hasn't been tried on an Intel Mac. Reports from other
  setups are welcome; please open an issue.
- **Virtual display:** Screenmigo creates it with a private macOS API (`CGVirtualDisplay`), as
  other display utilities do. A future macOS update could break it.
- **Screen capture:** Screenmigo captures the screen with an older macOS API. On macOS 15 and
  later, macOS may ask you from time to time to confirm that Screenmigo can keep recording.
- **iPhones:** they don't let web pages go full screen, so the display is sized to the visible
  part of the page instead.

## Privacy and security

- **Who can connect:**
  - devices that scanned the QR code (it carries a pairing key)
  - devices you approved with **Allow**
  - browsers on the Mac itself or connected over USB

  Anything else waits for your approval, which times out after two minutes. **Forget paired
  devices** issues a new key.
- **Encryption:**
  - The plain Wi‑Fi address sends the picture unencrypted on your local network.
  - HD mode is encrypted (HTTPS).
  - USB never leaves the cable.

  On networks you don't trust, use HD mode or USB.
- **What leaves the Mac:** nothing goes to the internet. The one exception is the optional
  Android USB tools download, which comes from Google.

## How it works

```
Mac                                                            Browser on the other screen
CGVirtualDisplay ─► CGDisplayStream ─► VideoToolbox H.264 ─┐
   (extra monitor)     (capture)         or JPEG            ├─► WebSocket ─► WebCodecs / <canvas>
CGEvent ◄────────────── touch, pen, mouse ◄─────────────────┘
```

| Path | What it does |
|------|--------------|
| `Sources/ScreenmigoPrivate/` | Objective-C shim for the private virtual-display API and the TLS identity |
| `Sources/Screenmigo/Session/ScreenSession.swift` | One screen: its display, capture → encode → send pipeline, flow control, and input |
| `Sources/Screenmigo/Net/` | Small HTTP/WebSocket server (Network.framework) and a self-signed certificate for HD mode |
| `Sources/Screenmigo/USB/ADBManager.swift` | Finds Android devices and sets up `adb reverse` |
| `Sources/Screenmigo/UI/` | The SwiftUI window |
| `Web/` | The page the screen runs: decoding, gestures, reconnection, full screen and wake lock |

**Keeping latency low:**
- The Mac keeps at most three frames in flight. When the network or the screen falls behind, it
  skips straight to the newest frame instead of queueing old ones.
- When the screen goes still, the last frame is re-sent at higher quality so text sharpens.

## Developer notes

- `build/Screenmigo.app/Contents/MacOS/Screenmigo --benchmark` measures the encoders on your Mac.
- `http://localhost:7070/?test=1` streams a test pattern. It needs no permissions and adds no
  display.
- Other page options:
  - `?codec=jpeg` forces JPEG.
  - `?fit=window` sizes the display to the browser window instead of the whole screen.
- Environment variables:

  | Variable | Effect |
  |----------|--------|
  | `SCREENMIGO_WEB_ROOT=/path` | Serves the web client from a folder, for editing it without rebuilding |
  | `SCREENMIGO_DEBUG=1` | Verbose logging |
  | `SCREENMIGO_SNAPSHOT=/path/shot.png` | Saves pictures of the app window a few seconds after launch |
- `swiftc -O Scripts/make-icons.swift -o build/make-icons && build/make-icons` redraws the app
  and web icons.

## License

[MIT](LICENSE): free to use, copy, change and share, including in your own projects. Keep the
copyright notice in copies.
