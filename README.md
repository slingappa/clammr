<p align="center">
  <img src="docs/icon.png" width="128" alt="Clammr icon">
</p>

<h1 align="center">Clammr</h1>

<p align="center"><b>Clamshell mode without closing the lid.</b></p>

A tiny macOS menu bar app that turns your MacBook's built-in display **fully off** while an external monitor is connected — lid stays open, keyboard and trackpad stay usable.

It can also **give the strip beside the notch back to your apps**: with *Use Notch Area* on, windows and full-screen apps use the whole screen height instead of stopping below the camera.

### Menu bar icon

A monochrome clam that adapts to light and dark menu bars. A slash means the built-in display is off.

<p align="center">
  <img src="docs/menubar.png" width="570" alt="Menu bar icon: on (left) and off (right), light and dark menu bars">
</p>

### Menu

```
┌──────────────────────────────────────┐
│ Clammr 1.2                           │
├──────────────────────────────────────┤
│ 🐚  Built-in Display          [●━━]  │
│     On · 1 external display          │
│ ▭   Use Notch Area            [━━●]  │
│     On · strip beside notch in use   │
├──────────────────────────────────────┤
│   Emergency restore: ⌃⌥⌘B            │
│ ✓ Keep Off After Wake/Reconnect      │
│   Launch at Login                    │
├──────────────────────────────────────┤
│   About Clammr                       │
│   View on GitHub                     │
├──────────────────────────────────────┤
│   Quit (restores display)        ⌘Q  │
└──────────────────────────────────────┘
```

## Why

macOS only disables the internal panel in clamshell mode (lid closed). With the lid open, dimming to zero brightness still leaves the panel as an active display — windows wander onto it, the cursor gets lost there, and the GPU keeps driving it.

Clammr **detaches** the panel instead: macOS treats it as unplugged, windows move to the external display, the backlight goes off.

## Features

- One switch to turn the built-in display off / on
- Refuses to turn off when no external display is connected
- **Auto-restores** the built-in display if the external monitor is unplugged
- **Keep Off After Wake/Reconnect** — re-detaches the panel when macOS brings it back after sleep
- Quitting restores the display
- Launch at Login
- **Use Notch Area** — apps use the full screen height on notched MacBooks (see below)
- One Swift file plus a small header, no dependencies
- Original artwork drawn in code: app icon (`make_icon.swift`) and menu icons (`ClamIcon`, `NotchGlyph` in `App.swift`) — no Apple SF Symbols

### Use Notch Area

On notched MacBooks macOS reserves the strip on both sides of the camera for the menu bar — even with the menu bar set to auto-hide, windows can't be moved or resized into it, and full-screen apps stop below it.

With **Use Notch Area** on, Clammr creates a notch-less virtual screen the exact size of your panel (e.g. 1512×982 at 2×, 120 Hz on a 14") and makes it your main screen, so your windows, menu bar and Dock live there with nothing reserved. It then shows that screen's live picture on the whole panel — including the strip beside the notch — pixel for pixel. Your pointer stays on the virtual screen, so clicking and typing work as usual.

- Needs **Screen Recording** permission (System Settings → Privacy & Security → Screen & System Audio Recording). macOS shows its recording indicator while it's on. After allowing it, quit and reopen Clammr once.
- Existing windows keep their size — use **Window → Fill** to make them full height. In Chrome, untick *View → Always Show Toolbar in Full Screen* so full-screen pages start at the very top.
- The camera housing still physically covers the top-centre of whatever is drawn there.
- Costs a little GPU time and about one frame of latency while on.
- Turning it off, quitting Clammr, closing the lid or turning the built-in display off puts everything back (layout and resolution). If Clammr crashes, macOS removes the virtual screen by itself.
- Uses the panel's resolution at the moment you turn it on; to change resolution, turn it off, change, turn it on.

## Requirements

- macOS 13 Ventura or later, Apple Silicon or Intel
- Tested on Apple Silicon, macOS 26

## Download

1. Grab `Clammr-<version>.zip` from the [latest release](https://github.com/slingappa/clammr/releases/latest).
2. Unzip and move **Clammr.app** to `~/Applications` (or `/Applications`).
3. Open it. Clammr isn't notarized by Apple, so macOS blocks the first launch:
   **System Settings → Privacy & Security → "Clammr was blocked…" → Open Anyway**.
   Or in Terminal: `xattr -dr com.apple.quarantine ~/Applications/Clammr.app`

## Build from source

Needs Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/slingappa/clammr.git
cd clammr
./build.sh            # builds ./Clammr.app
./build.sh install    # copies to ~/Applications and launches
./build.sh zip        # builds Clammr-<version>.zip for a release
```

Built locally, the app is ad-hoc signed and not quarantined, so it opens without a prompt.

## Usage

1. Connect an external monitor.
2. Click the clam icon in the menu bar.
3. Flip the **Built-in Display** switch off.

The icon shows a slash while the built-in display is off.

## If your screen goes black

Clammr brings the built-in display back by itself when the external monitor goes away — unplugged, while awake or asleep — usually within a second or two.

If it ever stays black anyway, press **⌃⌥⌘B** (Control-Option-Command-B). A small helper that runs separately from Clammr force-quits Clammr and turns the built-in display back on, then plays a sound. It works even if Clammr has frozen or crashed, and it also brings the display back on its own if Clammr crashed while the display was off and nothing else is connected.

Other ways out: plug the external monitor back in, quit Clammr, or log out / restart (the change only lasts for the current login session).

Diagnostics are written to `~/Library/Logs/Clammr.log`.

The helper is **Clammr Rescue** (red-cross icon). Clammr installs it at launch into `~/Library/Application Support/Clammr/` and runs it as a per-user LaunchAgent (`local.clammr.rescue`), so it shows up separately in System Settings → General → Login Items. To remove it:

```sh
launchctl bootout gui/$(id -u)/local.clammr.rescue
rm ~/Library/LaunchAgents/local.clammr.rescue.plist
rm -rf ~/Library/Application\ Support/Clammr
```

## How it works

Clammr calls the private CoreGraphics/SkyLight function `CGSConfigureDisplayEnabled` inside a standard display-configuration transaction, scoped to the current session:

```swift
CGBeginDisplayConfiguration(&cfg)
CGSConfigureDisplayEnabled(cfg, builtinID, false)
CGCompleteDisplayConfiguration(cfg, .forSession)
```

A `CGDisplayRegisterReconfigurationCallback` watches for monitors being plugged / unplugged and for sleep / wake, so the app can restore or re-detach the panel.

*Use Notch Area* creates a virtual display with the private `CGVirtualDisplay` classes (declared in `CGVirtualDisplay.h`), moves it into the panel's place with `CGConfigureDisplayOrigin`, streams it with ScreenCaptureKit into a borderless window that covers the whole panel, and keeps the pointer on the virtual display. Mirroring the virtual display onto the panel does **not** work — macOS draws mirrors below the notch. See [design.md](design.md) for full details.

## Caveats

- Uses **private, undocumented Apple APIs**. A future macOS update may break them. Not App Store eligible.
- Other display tools (e.g. BetterDisplay) running at the same time may also react to Clammr's virtual screen.
- Not affiliated with Apple. Inspired by the "disconnect display" and virtual-screen features of [BetterDisplay](https://github.com/waydabber/BetterDisplay).

## License

MIT — see [LICENSE](LICENSE).
