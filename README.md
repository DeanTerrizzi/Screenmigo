# Screenmigo

Screenmigo turns a tablet, phone or old laptop into an extra display for your Mac. macOS sees it
as a real second monitor: drag windows onto it, arrange it in Displays settings, and use it with
touch or a pen.

Nothing needs installing on the tablet. Screenmigo serves a web page, so any device with a modern
browser works. That includes Samsung Galaxy tablets (Chrome or Samsung Internet), iPads, Android
phones, Fire tablets and Chromebooks.

## Build and open

You only need Apple's Command Line Tools (`xcode-select --install`); Xcode isn't required.

```sh
./build.sh --run        # build build/Screenmigo.app and open it
./build.sh --install    # build, then copy it to /Applications
```

The script compiles with `swiftc` directly. `swift build` doesn't work with this Command Line
Tools install (its PackageDescription module is missing). `Package.swift` is kept for anyone who
opens the project in Xcode.

## First launch (one time)

1. **Screen Recording: required.** Click **Allow…** in Screenmigo, then turn Screenmigo on under
   System Preferences → Security & Privacy → Privacy → Screen Recording. (On macOS 13 and later:
   System Settings → Privacy & Security.) macOS then asks to reopen the app; let it.
2. **Accessibility: optional.** Needed only if you want to control the Mac by touch or pen from
   the tablet. It's in the same Privacy list.

> The build is signed "ad hoc", without an Apple developer certificate. After you **rebuild**,
> macOS treats it as a new app, so remove the old Screenmigo entries from both lists and allow
> it again. You don't need to do this between normal launches.

## Connect your Galaxy Tab

### Over Wi‑Fi (easiest)

1. Put the tablet on the same Wi‑Fi network as the Mac.
2. Scan the QR code in Screenmigo with the tablet's camera. You can also type the address shown,
   e.g. `http://192.168.1.20:7070`, into Chrome on the tablet. A typed address asks for your OK
   on the Mac the first time.
3. Tap **Start full screen**.
4. For the sharpest, smoothest picture, tap **Switch to HD mode**. The browser will warn that the
   connection isn't private: Screenmigo encrypts with its own certificate, which browsers can't
   check against a public authority. Tap **Advanced → Proceed**. The browser remembers your choice
   for a while, then asks again.

Why HD mode: browsers only allow hardware video decoding (WebCodecs) on secure pages. The plain
address still works everywhere, but it sends compressed still images (JPEG). That needs far
more Wi‑Fi bandwidth, and the frame rate drops on busy networks.

### Over USB (lowest delay, and the tablet charges)

1. On the tablet, turn on USB debugging:
   1. Open Settings → About tablet → Software information.
   2. Tap **Build number** seven times.
   3. Go to Settings → Developer options and turn on **USB debugging**.
2. In Screenmigo, click **Download Android USB tools**: about 15 MB from Google. Alternatively,
   run `brew install android-platform-tools`.
3. Plug in the tablet and tap **Allow** on it. Then click **Open on tablet** in Screenmigo, or
   open `http://localhost:7070` in Chrome on the tablet.

Over USB the page counts as secure, so you get hardware decoding without the certificate step.

## Using it

- **Arranging:** the tablet appears in Displays settings like any monitor. Screenmigo puts it to
  the right of your main display. Change that under **Position** in the app, or drag it in
  Displays settings and choose **Manual**.
- **Size:** choose **Larger text**, **Default**, **More space** or **Most space**, either in the
  app or from the tablet's menu.

**Touch and pen gestures:**

| On the tablet                   | On the Mac                        |
|---------------------------------|-----------------------------------|
| Tap                             | Click (tap twice to double-click) |
| Drag with one finger            | Click and drag                    |
| Long-press or two-finger tap    | Right-click                       |
| Two-finger drag                 | Scroll, with momentum             |
| Three-finger tap                | Open the Screenmigo menu          |
| S Pen                           | Pointer with pressure; hovering moves the pointer; the side button right-clicks |

**On the tablet**, the **•••** button in the corner opens a menu with:
- display size
- full screen
- live stats (frame rate, bitrate, latency)
- HD mode
- **Disconnect**

**On the Mac**, the menu-bar icon lists connected screens and can disconnect them.

**Dropped connections:** if the connection drops (Wi‑Fi blip, page reload, Mac app restarted),
the tablet reconnects by itself. Your windows stay on the display for 20 seconds while it does.

**Multiple screens:** up to four can be connected at once. Settings also offers **Mirror main
display** instead of extending.

## Troubleshooting

- **The tablet can't reach the Mac.**
  - Make sure both are on the same network. Guest networks often isolate devices from each other.
  - If macOS asks whether Screenmigo may accept incoming connections, click **Allow**.
  - If the app lists other addresses, try one of those.
- **Black screen, or "allow Screen Recording".** Grant Screen Recording (see above) and reopen
  Screenmigo. After a rebuild, remove the old entry and grant it again.
- **Touch does nothing.** Grant Accessibility, as above.
- **The tablet's screen turns off.** HD mode and USB keep it awake automatically. In plain Wi‑Fi
  mode Screenmigo tries a fallback, but if your tablet still dims, raise its screen timeout.
- **Choppy over Wi‑Fi.** Use HD mode or USB, prefer 5 GHz Wi‑Fi, or set **Quality** to
  **Balanced**.
- **Picture artifacts or a blank page on an unusual browser.** If its video decoder fails three
  times, the page switches to compatibility (JPEG) mode by itself. Adding `?codec=jpeg` to the
  address forces it.

## Privacy and security

- **Who can connect:**
  - Devices that scanned the QR code (it carries a pairing key).
  - Devices you approved with **Allow**.
  - Browsers connecting through USB or on this Mac.
  
  Anything else waits for your approval, which times out after two minutes. **Forget paired
  devices** issues a new key.
- **Encryption:** in plain Wi‑Fi mode the picture travels unencrypted on your local network. HD
  mode is encrypted (HTTPS), and USB never leaves the cable. On networks you don't trust, use HD
  mode or USB.
- **What leaves the Mac:** nothing goes to the internet. The one exception is the optional
  Android USB tools download, which comes from Google.
- **Private API:** Screenmigo creates the virtual display with a private macOS API
  (`CGVirtualDisplay`), as other display utilities do. A future macOS update could change it.

## How it works

```
Mac                                                            Tablet browser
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
| `Web/` | The page the tablet runs: decoding, gestures, reconnection, full screen and wake lock |

**Keeping latency low:**
- The Mac keeps at most three frames in flight. When the network or the tablet falls behind, it
  skips straight to the newest frame instead of queueing old ones.
- When the screen goes still, the last frame is re-sent at higher quality so text sharpens.

## Developer notes

- `build/Screenmigo.app/Contents/MacOS/Screenmigo --benchmark` measures the encoders on this Mac.
- `http://localhost:7070/?test=1` streams a test pattern. It needs no permissions and adds no
  display.
- Other page options: `?codec=jpeg` forces JPEG, and `?fit=window` sizes the display to the
  browser window instead of the whole screen.
- Environment variables:

  | Variable | Effect |
  |----------|--------|
  | `SCREENMIGO_WEB_ROOT=/path` | Serves the web client from a folder, for editing it without rebuilding |
  | `SCREENMIGO_DEBUG=1` | Verbose logging |
  | `SCREENMIGO_SNAPSHOT=/path/shot.png` | Saves pictures of the app window a few seconds after launch |
- `swiftc -O Scripts/make-icons.swift -o build/make-icons && build/make-icons` redraws the app
  and web icons.
