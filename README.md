# Screenshare

Show your Mac's windows on your phone so they look like they were made for it. The phone gets
one window per screen half when it's unfolded (or one window across both halves), and one
window when it's folded. Each window is resized on the Mac to the phone's shape and streamed at
the phone's exact pixel resolution, so text stays sharp instead of being a shrunken desktop.

Windows support is planned; the Mac sender comes first.

## How it works

```
Mac (menu-bar app)                                    Phone
ScreenCaptureKit ─▶ VideoToolbox HEVC ─▶ TCP ─────▶  AVSampleBufferDisplayLayer
  one stream per window, at the pane's pixel size    one layer per pane, drawn 1:1
Accessibility API ◀─ CGEvent input ◀──── TCP ◀─────  touches, scroll, keyboard
  resizes the window to the pane's shape
```

- **Discovery:** the phone advertises `_screenshare._tcp` over Bonjour, and the Mac lists phones
  it finds. Peer-to-peer is on, so it also works when the two aren't on the same Wi-Fi.
- **Pairing and encryption:** the first time, click **Pair…** on the Mac. Both screens then show
  the same 6-digit code; tap **Match** on both if they're the same, or **Doesn't match** to stop.
  Nothing is typed, so there's no secret to guess. Under the hood it's numeric comparison, as in
  Bluetooth pairing: an X25519 key exchange in which the Mac commits to its key before it sees the
  phone's, so a device in the middle can't steer the two codes to agree (a 1-in-a-million chance per
  try, with both of you watching). Only after both taps does each side derive a 256-bit key and keep
  it in the Keychain, so later connects are automatic. Every connection is TLS (ECDHE-PSK,
  ChaCha20-Poly1305 only; any other suite is refused); the Mac injects no input and streams no window
  until the phone has proved its key, and the phone ignores any connection that hasn't. If the
  connection drops right after the last Match, the pairing sorts itself out: the Mac counts it only
  once the phone logs in with the new key (and deletes it if the phone refuses it), and the phone
  stays open to pairing until that Mac's first login, so you just click **Pair…** again. Three failed
  pairings lock pairing for 30 s, doubling each time, and the lockout survives relaunching either
  app (the Mac counts it per phone ID, and also pauses all pairing for 30 s, doubling, after 6
  failures with any phones, so a fake that keeps changing its ID gains nothing; attempts that never
  reach the phone don't count). Forget a pairing on either side (phone: ••• ›
  Paired Macs; Mac: Forget This Phone). The handshake is documented in `Framing.swift`.
- **Layout:** `PaneLayout` decides how to divide the phone's screen. A display whose short side is
  at least 600 points and that is close to square counts as unfolded, and is split across its
  long side. Folding, unfolding or rotating sends a new layout, and the Mac restarts each stream
  at the new size.
- **Sharpness:** each window is captured at the pane's size in pixels and HEVC-encoded with
  a high bitrate cap. When motion stops, the last frame is encoded once more so text sharpens.
  An idle window sends no frames at all.
- **Latency:** no B-frames, real-time encoding, `TCP_NODELAY`, and frames shown as soon as they're
  decoded. If the network backs up, the sender skips frames rather than queueing them.
- **Layouts** (from the ••• button):
  - **Automatic:** two windows when unfolded, one when folded.
  - **One window**, **Two windows**, or **Span when unfolded**.
  - **Laptop:** one window above the fold, and a Mac keyboard with ⌘ ⌥ ⌃ ⇧ and a trackpad below
    it. Folded, the cover screen shows the window edge to edge as a landscape window: hold the phone
    sideways, or upright and it's drawn turned (top of the phone pointing left). Turning the phone
    doesn't restart the stream. On the keyboard, tap a modifier for the next key or tap it twice to lock it. On the trackpad,
    one finger moves the cursor, tap clicks, a two-finger tap right-clicks, two fingers scroll, and
    hold-then-move drags. Between the window and the keyboard, a row of buttons (app icon and name)
    lists the Mac's open windows: tap one to show it above and bring it to the front on the Mac, so
    you can switch apps without going back to the Mac. The list stays current as windows open and close.
    Long-press a button to **Close Window** or **Quit** the app on the Mac. The 🎤 button left of the
    trackpad is voice typing: tap, talk (the words show as you go), then tap again or ↑ to type it
    on the Mac, or ✕ to throw it away. It uses on-device speech recognition when the phone supports it.
- **Fill screen:** a toggle that works with any layout. The video goes edge to edge, under the camera
  cutout and rounded corners, and the ••• button fades. If an app won't let its window take the exact
  shape (minimum sizes), the Mac crops the window's edges instead of showing bars.
- **Input:** tap = click (tap twice to double-click), drag = click-drag, long press = right click,
  two-finger drag = scroll, pinch = zoom on the phone (two-finger double tap resets). The ••• button
  opens the keyboard and switches between layouts.

## Layout

| Path | What's there |
| --- | --- |
| `Shared/` | `ScreenshareKit` Swift package used by both apps: messages, wire format, layout math, networking. Has unit tests. |
| `MacSender/` | Menu-bar app: finds phones, captures and encodes windows, resizes them, injects input. |
| `iOSReceiver/` | Phone app: advertises itself, works out the pane layout, decodes and shows video, sends touches. |
| `project.yml` | XcodeGen spec that generates the Xcode project for both apps. |

## Building

Needs a Mac with Xcode 15 or later, macOS 14+ for the sender and iOS 17+ on the phone.

```sh
brew install xcodegen
xcodegen                      # creates Screenshare.xcodeproj
open Screenshare.xcodeproj
```

1. In each target's **Signing & Capabilities**, choose your team (the bundle IDs are
   `com.gagemcgilvra.screenshare.ios` / `.mac`).
2. Run **iOSReceiver** on your phone, and allow local network access when asked.
3. Run **MacSender**. It lives in the menu bar (phone icon). Allow **Screen Recording** and
   **Accessibility** from its menu, then quit and reopen it so macOS applies them.
4. Click **Pair…** next to your phone. Check that both screens show the same code and tap **Match**
   on both. After that the Mac connects by itself whenever Screenshare is open on the phone (until
   you click **Disconnect**, which holds until the phone app closes or goes to the background).
   To pair another Mac later, tap ••• › **Pair a new Mac** on the phone.
5. On the phone, tap a window for each side. Change it any time with ••• › **Window**, or with the
   row of app buttons above the keyboard. While the system keyboard is up there's one window on top
   and the app row fills the space down to the keyboard, with ••• at its end. **+ Open app** (or
   ••• › **Open an app…**) lists the Mac's installed apps with a search field; tapping one opens it on
   the Mac and shows its window on the phone.

Run the shared package's tests with `swift test --package-path Shared`.

**Debugging:** tick **Save debug info** in the Mac's menu. The Mac then writes
`~/Library/Logs/Screenshare/debug.log` (each layout the phone asks for, what each window was resized
to, the part of it captured, and where the window lands in the video) and, every 2 s, `pane-0.png` /
`pane-1.png`: the frame it's sending to each pane. That shows most layout problems without
screenshots from the phone. Untick it when done; nothing is written while it's off.

## Status

Both apps build unsigned and the shared tests pass; it hasn't been run on a device yet. The wire
format is `protocolVersion` 5 (TLS, and pairing by comparing codes), and the Mac refuses a phone on a different version, so
build both apps from the same commit.

- **Reconnects on its own.** If the phone drops off (locked, out of range), the Mac remembers which
  window was on which pane and reconnects when the phone shows up again. Disconnect forgets it.
- **Phone name.** iOS only reports "iPhone", so the phone adds a short code (e.g. "iPhone 7KQ2");
  rename it from the ••• menu.

Known gaps and next steps:

- **Pairing depends on you comparing the codes.** A device pretending to be your phone can't
  guess its way in any more, but if you tap Match on both screens without looking, a 1-in-a-million
  match is still a match. The pairing connection itself uses a public TLS key, so it's encrypted but
  nothing on it is trusted; the Mac reconnects with the new key before anything else happens.
- **A spoofed phone can undo a brand-new pairing.** The Mac treats a just-paired phone as
  unconfirmed until its first connection with the new key, and deletes the key if that handshake is
  refused (that's how a pairing the phone never saved gets cleaned up). A device pretending to be
  the phone during that first connect could make the Mac delete it, so you'd pair again. It can't
  get in, though.
- **Someone on your network can be a nuisance.** A fake phone can add look-alike names to the Mac's
  phone list (paired phones are always listed first, then the 5 newest others and a "+N more"
  count, and adverts with a malformed ID are dropped), or use up the Mac's pairing tries, and a fake Mac can use up the phone's (both
  then pause pairing for a while). Neither gets in. Packets before login are capped at 64 KB, and
  the phone drops connections that don't log in within 10 s.
- **A fake can copy a phone's whole advert.** Bonjour names and IDs aren't authenticated, so a
  device can advertise your phone's exact name *and* ID. One ID shows as one row, so the name, the
  ID suffix and even the "Paired" badge aren't proof of which device you're talking to. That's a
  nuisance only (DoS): connecting needs the paired key, and pairing stops unless the codes on both
  screens match, so the code comparison is what keeps a fake out. Names shown anywhere are cleaned
  first (no control, bidi, zero-width or line-break characters, no "·", at most 40 characters) and
  isolated, so a name can't reorder or imitate the ID suffix after it.
- **One Mac at a time.** While one paired Mac is connected, another paired Mac can't take over the
  phone; disconnect the first one.
- **Zooming is local.** Zooming in on the phone enlarges the existing pixels. Next: ask the Mac to
  capture just the zoomed region at full resolution.
- **Shared cursor.** Touch input moves the Mac's real cursor.
- **TCP only.** It's fine on a good local network, but a lost packet holds up the frames behind it.
  Next: send video over UDP and request a keyframe when a frame is lost.
- **4:2:0 color.** Fine colored text, like syntax highlighting, can fringe slightly. HEVC 4:4:4 is
  available on Apple silicon and could be offered as a "max quality" option.
- **Laptop posture isn't detected.** You pick Laptop yourself; the phone doesn't tell the app how
  far it's folded.
- **Hinge.** `PaneLayout.make` accepts a hinge gap, but the app passes 0. Set it once it's measured
  on real hardware.
- **Windows sender.** Planned with Windows.Graphics.Capture and Media Foundation, using the same wire
  format (`Shared/Sources/ScreenshareKit/Framing.swift` documents it).
