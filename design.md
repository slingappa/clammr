# Clammr — design

Name: "Clammr" = clamshell mode without physically closing the lid.

## Goal
Lightweight, single-purpose menu bar alternative to the "disconnect display" feature found in tools like BetterDisplay.
Turn the MacBook's internal panel fully off (detached from WindowServer, backlight off,
windows migrate to external) while lid stays open and an external HDMI/USB-C monitor is connected.

## Mechanism
Private SkyLight/CoreGraphics symbol, linked via `@_silgen_name`:

```swift
CGSConfigureDisplayEnabled(CGDisplayConfigRef, CGDirectDisplayID, Bool) -> CGError
```

Called inside a public display-config transaction:
`CGBeginDisplayConfiguration` → `CGSConfigureDisplayEnabled` → `CGCompleteDisplayConfiguration(.forSession)`.
`.forSession` = change reverts on logout/reboot (safety net).

## Feature 2: Use Notch Area (streaming)
Goal: app windows (normal and full screen) use the 32-pt strip beside the notch. Mirroring failed (see
"Investigated and rejected" below). Streaming was verified by prototype on 14" MBP / macOS 26.6 (2026-11-28):
user saw the red test bar **beside** the notch, pointer smooth and correctly placed, picture native.

### Mechanism
1. **Virtual display** (private `CGVirtualDisplay*` classes, `CGVirtualDisplay.h`, `-import-objc-header`):
   name "Clammr Notch Area", vendor/product/serial 0x434C/0x4E41/1, `maxPixels` = panel pixels,
   `sizeInMillimeters` = `CGDisplayScreenSize(builtin)`, `hiDPI = 1`, modes = current panel size (points) @120 and @60.
2. **Arrange** (after ~1 s, one transaction): virtual origin = panel's old origin (so it becomes main display when the
   panel was main, menu bar + Dock move to it); panel origin = (virtual.minX − width, virtual.minY). Then set the
   virtual mode explicitly (`CGConfigureDisplayWithDisplayMode`, same width/pixelWidth, highest refresh) — macOS
   remembers a virtual display's last mode per identity. Existing windows keep their global coordinates, which now
   fall on the virtual display, so they move there automatically (verified: 3/3 windows; no panel-off trick, no
   Accessibility needed).
3. **Full-panel window** on the panel: `FullPanelWindow` (borderless `NSWindow` subclass overriding
   `constrainFrameRect` to return the frame unchanged, `canBecomeKey = false`), frame = panel `NSScreen.frame`
   (full 982 pt incl. notch strip — verified not clamped), level `.screenSaver`,
   `[.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]`, `ignoresMouseEvents`, layer-backed view
   with `contentsGravity = .resize`. Re-framed to the panel screen on every reconcile.
4. **Stream** (ScreenCaptureKit): `SCShareableContent` → `SCDisplay` with virtual ID → `SCStream`
   (`SCContentFilter(display:excludingWindows: [])`, width/height = panel pixels, `minimumFrameInterval` 1/120,
   `showsCursor`, `queueDepth 5`, BGRA). Each frame's `IOSurface` (`CVPixelBufferGetIOSurface`) is set as the
   view layer's `contents` on main (actions disabled). Frames only arrive on change (~52 fps avg measured).
   `SCStreamDelegate.didStopWithError` → disable (marks a failure; no auto-retry for 10 s).
5. **Pointer**: 120 Hz timer reads `CGEvent(source:nil).location`. If it is inside the panel's bounds:
   came from the virtual display (last position inside virtual) → clamp to the virtual display (shared edge is a wall);
   came from anywhere else (external monitor) → warp to the 1:1 mapped point on the virtual display.
   The real pointer therefore always lives on the virtual display; the stream draws it.
6. **Permission**: Screen Recording. `CGPreflightScreenCaptureAccess()`; if false → `CGRequestScreenCaptureAccess()`
   and an alert (allow Clammr in System Settings → Privacy & Security → Screen & System Audio Recording; quit and
   reopen Clammr if it still fails). macOS shows its recording indicator while on.

### Off / safety
- Off: invalidate timer, `stopCapture` (async, not awaited), `orderOut` overlay, release the `CGVirtualDisplay`
  **without blocking the main queue** (its teardown runs on main; the prototype blocked main with sleeps/semaphores
  and took ~20 s). Then, after ~1 s of run-loop time, restore panel origin and original mode (via a same-width
  step mode if a direct switch is ignored — the 960x600 lesson). Waits use `RunLoop.main.run(until:)`, never
  `Thread.sleep`, so quit-time teardown also works.
- Crash: macOS destroys the virtual display with the process; windows return to the panel.
- `virtualDisplayID` (global, 0 when none) is excluded from `Displays.externals()`.
- Phases `.off/.starting/.on`; reconcile ignores notch checks while `.starting`.
- Intent `useNotchArea` (UserDefaults) restored at launch (1 s delay) and after the panel comes back.
- Panel offline (lid closed / Clammr off switch) → Notch Area off first. Built-in off switch: disable Notch Area,
  then disable panel ~1 s later.
- Resolution: uses the panel's mode at enable time; to change resolution, turn Notch Area off, change, turn on.

### UI
Second switch row "Use Notch Area" (`SwitchRowView`, generalized with title/icon), icon `NotchGlyph` (original
18x18 template: screen outline + notch, side strips filled when on). Subtitles: "Windows can use the strip beside
the notch" (on), "Starting…", "Off", "Built-in display is off", "No notch at this resolution",
"Needs Screen Recording permission".

## Finding the built-in display
Disabled displays vanish from `CGGetOnlineDisplayList`, but `CGDisplayIsBuiltin(id)` still returns 1
for the offline built-in ID (verified on Apple Silicon / macOS 26: ID 1). So:
1. online list + `CGDisplayIsBuiltin`, else
2. scan IDs 1…64 for `CGDisplayIsBuiltin(id) == 1`.

## App
AppKit app (`App.swift` + private-API header `CGVirtualDisplay.h`), bundle `Clammr.app`, `LSUIElement=true` (no Dock icon).

Menu bar icon: `ClamIcon` (in App.swift) — original monochrome template image drawn in an 18x18 grid: laptop-base bar, 5-lobe scallop shell (154° fan, R 9.6) hinged at (9,5) with hinge "ears", 4 ribs cut out with `.clear` blend; panel off adds a slash (2.6 clear gap + 1.2 stroke). `isTemplate = true` so macOS tints it for light/dark menu bars. No SF Symbols anywhere in the app.
Left-click opens menu, rebuilt on every open (`NSMenuDelegate.menuNeedsUpdate`):
- Header "Clammr <version>" (bold, disabled; version from `CFBundleShortVersionString`)
- (bottom, above Quit) "About Clammr" → standard About panel (`orderFrontStandardAboutPanel`, app activated first
  since `LSUIElement`), bundle app icon `AppIcon.icns` (no SF Symbol — Apple terms forbid SF Symbols as app icons/logos), credits = tagline + clickable `repoURL`, copyright from
  `NSHumanReadableCopyright` in Info.plist. "View on GitHub" → `NSWorkspace.open(repoURL)`.
  `repoURL` = https://github.com/slingappa/clammr (global constant in App.swift).
- Switch row (`SwitchRowView`, custom `NSMenuItem.view`, BetterDisplay-style): `ClamIcon` at 22pt (slashed when off),
  title "Built-in Display", subtitle "On/Off · N external displays", `NSSwitch` on the right.
  Switch disabled when panel on and no external display (subtitle: "Connect an external display first").
  Switch action `switchChanged(_:)`; menu stays open; `refreshIcon()` also re-syncs the switch on display changes.
- "Keep Off After Wake/Reconnect" checkbox (UserDefaults `keepOff`, default true)
- "Launch at Login" checkbox (`SMAppService.mainApp`)
- "Quit (restores display)" (⌘Q)

### State
`wantOff: Bool` — true only when this app turned the panel off.

### Display change handling
`CGDisplayRegisterReconfigurationCallback` → skip `beginConfigurationFlag` → debounce 0.5 s on main → `reconcile()`:
- built-in offline AND no externals → re-enable built-in, `wantOff=false` (HDMI unplugged safety).
- `wantOff` AND `keepOff` AND built-in online AND externals present → disable again
  (macOS re-enables panel after sleep/wake or lid events).
- refresh icon.

### Exit safety
`applicationWillTerminate` and SIGINT/SIGTERM/SIGHUP: if `wantOff` → re-enable built-in.
Panel turned off by another tool (e.g. BetterDisplay) is not touched on quit.

### Never a black screen (added 2026-12-11 after a real incident)
Incident (`pmset -g log`): external unplugged while asleep; lid opened on battery → `Wake … lid` →
"Display is turned on" → panel still disabled by Clammr, no external → no active display → 27 s later
`Entering Sleep state due to 'Clamshell Sleep'`. User saw only black. Causes: reconcile is driven only by
`CGDisplayRegisterReconfigurationCallback` (no change event on wake when the external vanished during sleep);
App Nap can delay the 0.5 s debounce on a windowless `LSUIElement` app; `setBuiltin(true)` was not verified/retried.
Defences, layered:
1. **Panel on before sleep**: `NSWorkspace.willSleepNotification` → if Clammr turned the panel off, re-enable it
   synchronously (keep `wantOff`). After wake, `reconcile()`'s keepOff rule turns it off again only if an external
   is present; otherwise the panel simply stays on.
2. **Wake hooks**: `NSWorkspace.didWakeNotification` and `screensDidWakeNotification` → `reconcile()` immediately and
   again after 2 s (no debounce).
3. **Watchdog**: `DispatchSourceTimer` on its own serial queue ("clammr.watchdog"), every 2 s (leeway 0.5 s):
   `PanelGuard.shouldRestore()` → `setBuiltin(true)`, 0.4 s wait, up to 3 tries, then `disarm()` and update UI on main.
   Runs off the main thread so a modal alert or busy main thread cannot stop it (a main-thread `Timer` did get stuck
   behind an invisible `NSAlert.runModal`, see incident 2).
3a. **PanelGuard** (lock-protected): `turnPanelOff()` records `externalsAtOff` = the external IDs online when Clammr
   switched the panel off. `shouldRestore()` = panel offline AND (no externals at all, OR none of `externalsAtOff`
   online). Displays that appear later (macOS's placeholder screen when nothing real is left, other tools' virtual
   screens) don't count. Disarmed on restore / user switches the panel on.
3b. **Remembered panel ID**: `Displays.builtinID()` caches the last ID it saw. When the last external disappears with
   the panel disabled, WindowServer forgets the panel entirely (`CGDisplayIsBuiltin/IsOnline(1) == -1`, placeholder
   display appears), so scanning finds nothing — but `CGSConfigureDisplayEnabled(cachedID, true)` still works
   (probe: panel back 1.0 s later).
4. **No App Nap**: `ProcessInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep)` held for the app's life,
   plus `NSAppSleepDisabled = true` in Info.plist. Does not block system sleep.
5. **Verified restore**: `restoreBuiltin()` calls `setBuiltin(true)`, checks `Displays.builtinOn` after 0.4 s, retries up
   to 3 times; clears `wantOff`.
6. **No modal alerts for automatic failures**: `NotchArea.onError(message, userInitiated)`; automatic failures only
   log and show "Off · last start failed" in the menu row. Alerts only right after the user flips a switch.
7. **No Notch Area restart mid switch-off**: `pendingOff` is set between the user's "panel off" (Notch Area torn
   down first) and the delayed panel disable; `reconcile()` won't auto-enable Notch Area or apply keep-off meanwhile.
8. **File log** `~/Library/Logs/Clammr.log` (`clog`): every reconcile, setBuiltin result, restore attempt, watchdog
   action, sleep/wake. NSLog output of this ad-hoc/self-signed app is not visible in `log show`.

Incident 2 (same day, after defences 1–5): user switched the panel off with Notch Area on, pulled HDMI → black.
Log + 0.25 s display sampler showed (a) reconcile restarted Notch Area during the 1.5 s pending panel-off →
`configure: complete failed 1001` → `fail()` → modal `NSAlert` on the vanished virtual screen → main thread stuck in
`runModal` (also ignored SIGTERM; needed `kill -9`); (b) on unplug an unknown placeholder display appeared and was
counted as external; (c) restore then failed with "built-in display not found" because WindowServer had forgotten
display 1. Fixed by 3, 3a, 3b, 6, 7. Verified: panel off → pull HDMI → panel back in 0.7 s.

Note: a Clammr crash or `kill -9` while the panel is off leaves it off (session-scoped disable outlives the process);
any process can re-enable it (`CGSConfigureDisplayEnabled(1, true)` from a separate script worked). On next launch the
watchdog restores it if no external is online.

Known gap: an external that is switched off/standby but still reports as online keeps counting as present (macOS gives
no reliable signal); unplugging it, or sleep/wake (rule 1), restores the panel.

### Rescue agent + emergency hotkey ⌃⌥⌘B (added 2026-12-11)
Last line of defence for anything above failing, Clammr hanging, or Clammr crashing with the panel off (the disable
outlives the process). Must not depend on the Clammr process, so it is a **separate process**:
- **"Clammr Rescue"**: same executable, packaged by build.sh as `Clammr.app/Contents/Helpers/Clammr Rescue.app`
  (bundle ID `local.clammr.rescue`, executable `ClammrRescue`, `LSUIElement`, own icon `RescueIcon.icns` = app icon +
  red rescue badge via `make_icon.swift --rescue`). Rescue mode = `--rescue` argument or that bundle ID.
  Two lessons from testing: (1) it needs its own bundle ID — running the rescue process from Clammr's own bundle made
  LaunchServices treat Clammr as already running, so `open Clammr.app` / Launch at Login did nothing; (2) it must run
  from **outside** Clammr.app — Login Items (BTM) names a LaunchAgent after the outermost app bundle, so a helper inside
  Clammr.app appeared as a second "Clammr" with the same icon. So at every launch `RescueAgent.ensureInstalled()`
  copies it to `~/Library/Application Support/Clammr/Clammr Rescue.app` when the bundled executable or Info.plist
  differs (bootout first, so the old helper is stopped), which also guarantees the running helper matches the build.
- LaunchAgent `~/Library/LaunchAgents/local.clammr.rescue.plist`: `ProgramArguments [<copied exe>, --rescue]`,
  `RunAtLoad`, `KeepAlive`, `ProcessType Interactive`, `LimitLoadToSessionType Aqua`; (re)loaded with
  `launchctl bootout` + `launchctl bootstrap gui/<uid>` when the plist changed, the helper was updated, or it isn't running.
- `--rescue` mode (top of `main`, before any AppDelegate): `NSApplication` with activation policy `.prohibited`
  (no Dock icon, no menu bar item), Carbon `RegisterEventHotKey` for ⌃⌥⌘B (`kVK_ANSI_B`, control+option+command;
  works without Accessibility permission), and its own watchdog every 3 s.
- Hotkey action: force-kill every other `Clammr` process (`pgrep -x Clammr`, excluding its own pid, `SIGKILL` — a hung
  main app ignores SIGTERM), wait 0.5 s (its virtual display goes away with it), `setBuiltin(true)` up to 3 tries,
  play the "Glass" sound (feedback with a black screen), log everything to `Clammr.log` with a `rescue:` prefix.
  It does not relaunch Clammr.
- Rescue watchdog: panel ID unknown to WindowServer (`CGDisplayIsBuiltin(id) == -1`, the "forgotten panel" state that
  only occurs when no real display is left) or no display online at all → `setBuiltin(true)`. Never acts while a real
  external is connected, so it does not fight a deliberate panel-off.
- `Displays.builtinID()` falls back to ID 1 when nothing was ever seen and ID 1 is unknown (-1): Apple-silicon panels
  are display 1; a fresh rescue process may start in the forgotten state.
- Menu shows a disabled hint row "Emergency restore: ⌃⌥⌘B".
- Remove: `launchctl bootout gui/$(id -u)/local.clammr.rescue; rm ~/Library/LaunchAgents/local.clammr.rescue.plist;
  rm -rf ~/Library/Application\ Support/Clammr`.
- Verified 2026-12-11: Login Items shows "Clammr" (app) and "Clammr Rescue" (legacy agent, own icon); helper runs from
  Application Support; ⌃⌥⌘B → Clammr killed in 30 ms, panel on, helper alive; Clammr reopens normally.

## Safety rules
1. Never disable when no external display is online.
2. Auto-restore when last external disappears.
3. Recovery if stuck black: ⌃⌥⌘B (Clammr Rescue), unplug/replug the external, quit Clammr, log out, or reboot.

## Files
- `README.md` — user-facing overview, build, usage, recovery.
- `LICENSE` — MIT.
- `.gitignore` — ignores build output `Clammr.app/`.
- `App.swift` — whole app.
- `make_icon.swift` — draws the original app icon (CoreGraphics, no external assets): night-blue rounded
  square, scallop-shell lid (7 lobes, radial ribs, growth rings, peach gradient) hinged on a light-grey laptop
  base = "clamshell". `build.sh` renders 1024px PNG → `sips` sizes 16–1024 → `iconutil` → `Resources/AppIcon.icns`,
  referenced by `CFBundleIconFile`. Also used automatically by the About panel.
- `build.sh` — compiles universal binary (arm64 + x86_64, `-target <arch>-apple-macos13.0`, `lipo`) with `swiftc -O -swift-version 5`, assembles `Clammr.app`
  (Info.plist written inline), codesigns with the keychain identity "Clammr Local Signing" when present (self-signed, stable TCC identity: designated requirement = identifier + certificate leaf, so Screen Recording permission survives rebuilds), else ad-hoc. `./build.sh install` copies to `~/Applications` and launches; `./build.sh zip` makes `Clammr-<ver>.zip` (`ditto -c -k --keepParent`) for GitHub releases (gitignored).
- `docs/icon.png` (256px app icon) and `docs/menubar.png` (menu bar icon on/off, light/dark preview) — README images,
  regenerated by hand from `make_icon.swift` / `ClamIcon` when the artwork changes.

## Limits
- Private API: may break on future macOS; not App Store-safe.
- Not notarized (self-signed or ad-hoc): downloaded copies need System Settings → Privacy & Security → Open Anyway on first launch.
- Signing certificate setup (one-time, per machine): self-signed cert CN "Clammr Local Signing" with EKU codeSigning (openssl req -x509 … ; export p12 with `-legacy` for OpenSSL 3 or macOS import fails with "MAC verification failed"; `security import -T /usr/bin/codesign`; `security add-trusted-cert -r trustRoot -p codeSign`). Switching identity changes the TCC identity once: re-allow Screen Recording after the first signed build.
- Built on Apple Silicon, macOS 26, Swift 6.3.

## Investigated and rejected: using the strip beside the notch (2026-11-28)
Goal was to let app windows use the 32-pt strip beside the notch (14" MBP, 1512x982 @2x). Findings:
- WindowServer clamps normal windows to `visibleFrame` (y ≥ 32, height 950) even with menu bar auto-hide;
  Finder `bounds` and Accessibility `AXPosition {0,0}` both land at y=32.
- Frida / `task_for_pid` injection (restyle other apps' windows to borderless + screen frame) works but needs SIP off
  or re-signing apps — rejected.
- Notch-less virtual display (`CGVirtualDisplay`, 1512x982 @2x 120 Hz) **mirrored** onto the panel: the virtual
  screen reports full 1512x982 usable, but macOS draws the mirror into the panel's area **below** the notch
  (user-verified with a red test bar at the top 32 pt: it appeared under the notch). No space gained. Code kept on
  branch `notch-mirroring-attempt` (commit e6db002).
- Lessons from that attempt: mode lists need `kCGDisplayShowDuplicateLowResolutionModes` to show @2x modes; macOS
  remembers a virtual display's last mode per vendor/product/serial, so set it explicitly; on first run the panel was
  left at 960x600 (BetterDisplay also running) and a direct switch back to 1512x982 was ignored until going via
  1512x945 — any future attempt must save and restore the panel mode. Verify visually; `NSScreen`/`CGDisplay`
  numbers describe the virtual screen, not what the panel shows.
- Chrome note: Chrome full screen keeps tabs/toolbar and the menu bar at the top while
  View → "Always Show Toolbar in Full Screen" is ticked.
- Follow-up (built, see Feature 2): stream the virtual display into a borderless full-panel window owned by Clammr
  (ScreenCaptureKit, Screen Recording permission), cursor kept on the virtual display. Prototype separately first.

## Feature 2 verification log (2026-11-28, 14" MBP, macOS 26.6, BetterDisplay also running)
- Prototype (StreamProto): red bar beside notch, pointer smooth, picture native; ~52 fps avg, 3024x1964 frames.
  Prototype teardown blocked main (semaphore + sleeps) → ~20 s; fixed in app by never blocking main (`pump`).
- Window migration test: making the virtual display main at the panel's origin moved 3/3 windows onto it without
  disabling the panel; releasing it moved them back.
- In Clammr: switch on → red bar beside notch, input normal, all windows present. Quit → panel restored
  1512x982 @120 at 0,0 within 4 s. Relaunch with intent on → auto-enabled. Switch off → panel restored, windows back.
- Permission gotcha: `CGPreflightScreenCaptureAccess()` is cached per process (false until relaunch after granting),
  and every ad-hoc rebuild is a new code identity for TCC. Fix: request at most once per launch, then try SCK anyway;
  on `SCStreamError.userDeclined` tell the user to allow + quit/reopen. Dev builds: `tccutil reset ScreenCapture local.clammr`.
- Menu polish: switch rows use fixed geometry (switch pinned 14 pt from the right, labels truncate) so both switches
  align; `NotchGlyph` drawn on `ClamIcon`'s footprint (same base bar, same height) so the icons match in size.
- Untested: with an external monitor connected; sleep/wake while on; lid close while on.
Verified 2026-12-11 (HDMI unplugged, panel only, Notch Area on): (1) ⌃⌥⌘B via System Events → rescue killed main
Clammr in 30 ms, virtual display gone, panel on, rescue still running under launchd. (2) Main Clammr not running,
panel disabled with no display left → rescue watchdog saw placeholder display 102, re-enabled panel ID 1 ~1.5 s later.
Retest with helper bundle (2026-12-11): ⌃⌥⌘B killed main Clammr (30 ms), panel on; `open Clammr.app` then started the
main app normally while ClammrRescue kept running (same pid), agent not reinstalled (plist up to date).
