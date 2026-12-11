// Clammr — clamshell mode without closing the lid: menu bar switches to turn the MacBook built-in display off/on
// and to let windows use the strip beside the notch. See design.md.
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import CoreMedia
import ScreenCaptureKit
import ServiceManagement

@_silgen_name("CGSConfigureDisplayEnabled")
func CGSConfigureDisplayEnabled(_ config: CGDisplayConfigRef, _ display: CGDirectDisplayID, _ enabled: Bool) -> CGError

let repoURL = URL(string: "https://github.com/slingappa/clammr")!
let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"

/// ID of Clammr's own virtual display while "Use Notch Area" is on, else 0. Never counted as an external monitor.
var virtualDisplayID: CGDirectDisplayID = 0

/// Append a timestamped line to ~/Library/Logs/Clammr.log (NSLog output of this app is not visible in `log show`).
func clog(_ message: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Clammr.log")
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    let line = "\(df.string(from: Date())) \(message)\n"
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// One-line snapshot of the display state for the log.
func displayState() -> String {
    let ids = Displays.online()
    let list = ids.map { "\($0)\(CGDisplayIsBuiltin($0) != 0 ? "b" : "")\($0 == virtualDisplayID ? "v" : "")" }
    return "online=[\(list.joined(separator: ","))] builtinOn=\(Displays.builtinOn) externals=\(Displays.externals().count)"
}

/// Runs the main run loop for `seconds` instead of blocking it (CGVirtualDisplay teardown needs the main queue).
func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

// MARK: - Display helpers

enum Displays {
    static func online() -> [CGDirectDisplayID] {
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &n) == .success, n > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        guard CGGetOnlineDisplayList(n, &ids, &n) == .success else { return [] }
        return Array(ids.prefix(Int(n)))
    }

    static func onlineBuiltin() -> CGDirectDisplayID? {
        online().first { CGDisplayIsBuiltin($0) != 0 }
    }

    static func externals() -> [CGDirectDisplayID] {
        online().filter { CGDisplayIsBuiltin($0) == 0 && $0 != virtualDisplayID }
    }

    private static let idLock = NSLock()
    private static var lastBuiltinID: CGDirectDisplayID?

    /// Built-in ID even when offline: CGDisplayIsBuiltin still answers for disabled IDs — except when the last
    /// external goes away while the panel is disabled. Then WindowServer forgets the panel entirely
    /// (CGDisplayIsBuiltin/IsOnline return -1, a placeholder display appears), yet re-enabling the remembered ID
    /// still works (verified 2026-12-11: panel back ~1 s later). So remember the ID whenever it is seen.
    static func builtinID() -> CGDirectDisplayID? {
        let found = onlineBuiltin() ?? (1...64).map { CGDirectDisplayID($0) }.first { CGDisplayIsBuiltin($0) == 1 }
        idLock.lock(); defer { idLock.unlock() }
        if let found { lastBuiltinID = found; return found }
        if let lastBuiltinID { return lastBuiltinID }
        // Never seen in this process and ID 1 is unknown to WindowServer: the forgotten-panel state. Apple-silicon
        // panels are display 1 (a fresh rescue process may start in exactly this state).
        return isUnknown(1) ? 1 : nil
    }

    /// WindowServer answers -1 for display IDs it does not know (boolean_t is signed on one arch, unsigned on the other).
    static func isUnknown(_ id: CGDirectDisplayID) -> Bool {
        UInt32(truncatingIfNeeded: CGDisplayIsBuiltin(id)) == UInt32.max
    }

    static var builtinOn: Bool { onlineBuiltin() != nil }

    @discardableResult
    static func setBuiltin(_ enabled: Bool) -> Bool {
        guard let id = builtinID() else { clog("setBuiltin(\(enabled)): built-in display not found"); return false }
        var err = CGError.success
        let ok = configure { c in err = CGSConfigureDisplayEnabled(c, id, enabled); return err }
        clog("setBuiltin(\(enabled)) id=\(id) cgsErr=\(err.rawValue) ok=\(ok)")
        return ok
    }

    /// All modes including the @2x (HiDPI) ones, which macOS hides without this option.
    static func allModes(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
    }

    /// Runs one display-configuration transaction (session-scoped). Returns false and cancels on any error.
    @discardableResult
    static func configure(_ body: (CGDisplayConfigRef) -> CGError) -> Bool {
        var cfg: CGDisplayConfigRef?
        let b = CGBeginDisplayConfiguration(&cfg)
        guard b == .success, let c = cfg else { clog("configure: begin failed \(b.rawValue)"); return false }
        let err = body(c)
        guard err == .success else {
            CGCancelDisplayConfiguration(c)
            clog("configure: body error \(err.rawValue)")
            return false
        }
        let done = CGCompleteDisplayConfiguration(c, .forSession)
        if done != .success { clog("configure: complete failed \(done.rawValue)") }
        return done == .success
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
    }
}

// MARK: - Notch Area (virtual display streamed onto the whole panel)

/// Borderless window allowed to cover the whole screen, including the strip beside the notch.
final class FullPanelWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Receives ScreenCaptureKit frames and shows each frame's IOSurface in the overlay's layer.
final class FrameSink: NSObject, SCStreamOutput, SCStreamDelegate {
    weak var layer: CALayer?
    var onStop: ((Error) -> Void)?

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sb),
              let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        DispatchQueue.main.async { [weak self] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self?.layer?.contents = surface
            CATransaction.commit()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.onStop?(error) }
    }
}

/// "Use Notch Area": a notch-less virtual display the size of the panel becomes where windows live; its live picture
/// is streamed into a window that covers the entire panel, including the strip beside the notch.
/// See design.md "Feature 2: Use Notch Area (streaming)".
final class NotchArea {
    enum Phase { case off, starting, on }

    private(set) var phase: Phase = .off
    private var virtual: CGVirtualDisplay?
    private var builtin: CGDirectDisplayID = 0
    private var originalMode: CGDisplayMode?
    private var originalOrigin = CGPoint.zero
    private var overlay: FullPanelWindow?
    private var stream: SCStream?
    private let sink = FrameSink()
    private var cursorTimer: Timer?
    private var lastCursorInVirtual = false
    private var generation = 0                // bumps on disable; stale async steps check it
    private var restorePending = false
    private var lastFailure: Date?
    private var requestedPermission = false
    /// True while the current start attempt was triggered by the user flipping the switch (only then may it alert).
    private var attemptIsUserInitiated = false
    var onChange: (() -> Void)?
    /// (message, userInitiated). Automatic failures must never block the main thread with a modal alert.
    var onError: ((String, Bool) -> Void)?

    init() {
        sink.onStop = { [weak self] err in self?.fail("Screen streaming stopped: \(err.localizedDescription)") }
    }

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// True when the panel is online and its current mode reserves a strip for the notch.
    static func builtinHasNotch() -> Bool {
        guard let id = Displays.onlineBuiltin(),
              let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return false }
        return screen.safeAreaInsets.top > 0
    }

    /// Automatic (re)enable is allowed only without prompting and not right after a failure.
    var canAutoEnable: Bool {
        !restorePending && Self.hasPermission && (lastFailure.map { Date().timeIntervalSince($0) > 10 } ?? true)
    }

    func enable(userInitiated: Bool) {
        guard phase == .off, !restorePending, let id = Displays.onlineBuiltin(), Self.builtinHasNotch(),
              let cur = CGDisplayCopyDisplayMode(id) else { return }
        attemptIsUserInitiated = userInitiated
        // CGPreflightScreenCaptureAccess() is cached per process: it stays false after the user grants access until
        // Clammr is relaunched. So ask at most once per launch, then just try — ScreenCaptureKit checks the live
        // permission and fails with a clear error if it's really missing.
        if !Self.hasPermission {
            guard userInitiated else { return }
            if !requestedPermission {
                requestedPermission = true
                CGRequestScreenCaptureAccess()
            }
        }
        builtin = id
        originalMode = cur
        originalOrigin = CGDisplayBounds(id).origin
        lastFailure = nil

        let desc = CGVirtualDisplayDescriptor()
        desc.setDispatchQueue(DispatchQueue.main)
        desc.name = "Clammr Notch Area"
        desc.maxPixelsWide = UInt32(cur.pixelWidth)
        desc.maxPixelsHigh = UInt32(cur.pixelHeight)
        desc.sizeInMillimeters = CGDisplayScreenSize(id)
        desc.vendorID = 0x434C
        desc.productID = 0x4E41
        desc.serialNum = 1
        guard let vd = CGVirtualDisplay(descriptor: desc) else { return fail("Could not create the virtual display.") }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        settings.modes = [120.0, 60.0].map {
            CGVirtualDisplayMode(width: UInt(cur.width), height: UInt(cur.height), refreshRate: $0)
        }
        guard vd.apply(settings) else { return fail("Could not configure the virtual display.") }

        virtual = vd
        virtualDisplayID = vd.displayID
        phase = .starting
        generation += 1
        onChange?()
        // The virtual display needs a moment to come online.
        after(1.0) { $0.arrange() }
    }

    /// Runs `step` later unless Notch Area was disabled (or restarted) in the meantime.
    private func after(_ seconds: Double, _ step: @escaping (NotchArea) -> Void) {
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == gen, self.virtual != nil else { return }
            step(self)
        }
    }

    /// Virtual display takes the panel's place (main display, menu bar, windows); panel moves to its left.
    private func arrange() {
        guard let vid = virtual?.displayID, let cur = originalMode else { return }
        let x = Int32(originalOrigin.x), y = Int32(originalOrigin.y)
        let ok = Displays.configure { c in
            let e = CGConfigureDisplayOrigin(c, vid, x, y)
            guard e == .success else { return e }
            return CGConfigureDisplayOrigin(c, builtin, x - Int32(cur.width), y)
        }
        guard ok else { return fail("Could not arrange the displays.") }
        // macOS remembers a virtual display's last mode; always set the intended @2x one explicitly.
        if let m = Displays.allModes(vid)
            .filter({ $0.width == cur.width && $0.pixelWidth == cur.pixelWidth })
            .max(by: { $0.refreshRate < $1.refreshRate }) {
            Displays.configure { CGConfigureDisplayWithDisplayMode($0, vid, m, nil) }
        }
        after(1.0) { $0.startStreaming() }
    }

    private func panelScreen() -> NSScreen? { NSScreen.screens.first { $0.displayID == builtin } }

    private func startStreaming() {
        guard let vid = virtual?.displayID, let cur = originalMode else { return }
        showOverlay()
        startCursorTracking()
        let gen = generation
        let sink = self.sink
        Task { [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == vid }) else {
                    throw NSError(domain: "Clammr", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "virtual display not available for capture"])
                }
                let cfg = SCStreamConfiguration()
                cfg.width = cur.pixelWidth
                cfg.height = cur.pixelHeight
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 120)
                cfg.showsCursor = true
                cfg.queueDepth = 5
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                                 configuration: cfg, delegate: sink)
                try s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: DispatchQueue(label: "clammr.frames"))
                try await s.startCapture()
                DispatchQueue.main.async {
                    guard let self, self.generation == gen, self.virtual != nil else { s.stopCapture { _ in }; return }
                    self.stream = s
                    self.phase = .on
                    self.attemptIsUserInitiated = false
                    self.onChange?()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.generation == gen else { return }
                    let tcc = (error as NSError).domain == SCStreamErrorDomain
                        && (error as NSError).code == SCStreamError.userDeclined.rawValue
                    self.fail(tcc
                        ? "Clammr needs Screen Recording access to use the notch area.\n\n"
                          + "Allow Clammr in System Settings → Privacy & Security → Screen & System Audio Recording, "
                          + "then quit and reopen Clammr (macOS only applies the change after a relaunch)."
                        : "Could not stream the notch area: \(error.localizedDescription)")
                }
            }
        }
    }

    private func showOverlay() {
        guard let screen = panelScreen() else { return }
        let w = overlay ?? {
            let w = FullPanelWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered,
                                    defer: false, screen: screen)
            w.level = .screenSaver
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.backgroundColor = .black
            w.ignoresMouseEvents = true
            w.hasShadow = false
            w.isReleasedWhenClosed = false
            let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.wantsLayer = true
            v.layer?.contentsGravity = .resize
            v.layer?.backgroundColor = NSColor.black.cgColor
            w.contentView = v
            return w
        }()
        w.setFrame(screen.frame, display: true)
        w.orderFrontRegardless()
        overlay = w
        sink.layer = w.contentView?.layer
    }

    /// Keep the overlay exactly on the panel after display changes.
    func refreshOverlayFrame() {
        guard phase != .off, let screen = panelScreen(), let w = overlay else { return }
        if w.frame != screen.frame { w.setFrame(screen.frame, display: true) }
        w.orderFrontRegardless()
    }

    /// The real pointer always lives on the virtual display (the stream draws it). Entering the panel from an
    /// external monitor maps 1:1 onto the virtual display; the shared panel/virtual edge acts as a wall.
    private func startCursorTracking() {
        guard let vid = virtual?.displayID else { return }
        let vb = CGDisplayBounds(vid)
        CGWarpMouseCursorPosition(CGPoint(x: vb.midX, y: vb.midY))
        lastCursorInVirtual = true
        let t = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in self?.trackCursor() }
        RunLoop.main.add(t, forMode: .common)       // keep running while menus are open
        cursorTimer = t
    }

    private func trackCursor() {
        guard let vid = virtual?.displayID, let loc = CGEvent(source: nil)?.location else { return }
        let vb = CGDisplayBounds(vid), pb = CGDisplayBounds(builtin)
        if vb.contains(loc) { lastCursorInVirtual = true; return }
        guard pb.contains(loc) else { lastCursorInVirtual = false; return }
        let p = lastCursorInVirtual
            ? CGPoint(x: min(max(loc.x, vb.minX), vb.maxX - 1), y: min(max(loc.y, vb.minY), vb.maxY - 1))
            : CGPoint(x: vb.minX + (loc.x - pb.minX), y: vb.minY + (loc.y - pb.minY))
        CGWarpMouseCursorPosition(p)
        CGAssociateMouseAndMouseCursorPosition(1)
        lastCursorInVirtual = true
    }

    /// Turn off. `sync` (quit) restores the panel before returning; otherwise restore runs ~1 s later.
    func disable(sync: Bool = false) {
        guard virtual != nil || phase != .off else { return }
        generation += 1
        cursorTimer?.invalidate()
        cursorTimer = nil
        stream?.stopCapture { _ in }
        stream = nil
        sink.layer = nil
        overlay?.orderOut(nil)
        let hadVirtual = virtual != nil
        virtual = nil                                // releases the display; windows return to the panel
        virtualDisplayID = 0
        phase = .off
        guard hadVirtual else { onChange?(); return }
        restorePending = true
        onChange?()
        if sync {
            pump(1.0)
            restorePanel()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.restorePanel() }
        }
    }

    /// Put the panel back where and how it was. A direct mode switch is sometimes ignored right after a virtual
    /// display goes away (seen: 960x600 → 1512x982 no-op), so retry once via another HiDPI mode of the same width.
    private func restorePanel() {
        defer { restorePending = false; originalMode = nil; onChange?() }
        guard let orig = originalMode, Displays.online().contains(builtin) else { return }
        if Displays.online().count > 1 {
            let x = Int32(originalOrigin.x), y = Int32(originalOrigin.y)
            Displays.configure { CGConfigureDisplayOrigin($0, builtin, x, y) }
        }
        func same(_ m: CGDisplayMode?) -> Bool {
            m?.width == orig.width && m?.height == orig.height && m?.pixelWidth == orig.pixelWidth
        }
        func set(_ m: CGDisplayMode) {
            Displays.configure { CGConfigureDisplayWithDisplayMode($0, builtin, m, nil) }
            pump(0.3)
        }
        let all = Displays.allModes(builtin)
        let target = all.first { $0.ioDisplayModeID == orig.ioDisplayModeID && same($0) } ?? orig
        if !same(CGDisplayCopyDisplayMode(builtin)) { set(target) }
        if !same(CGDisplayCopyDisplayMode(builtin)), let step = all.first(where: {
            $0.width == orig.width && $0.pixelWidth == orig.pixelWidth && $0.height != orig.height
        }) {
            set(step)
            set(target)
        }
    }

    private func fail(_ message: String) {
        clog("notch failure: \(message)")
        let user = attemptIsUserInitiated && phase == .starting
        attemptIsUserInitiated = false
        lastFailure = Date()
        disable()
        onError?(message, user)
    }
}

// MARK: - Icons

/// Monochrome template clam icon for the menu bar / switch row (original artwork, no SF Symbols).
enum ClamIcon {
    static func image(off: Bool, size: CGFloat = 18) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: rect.width / 18, y: rect.height / 18)
            draw(ctx, off: off)
            return true
        }
        img.isTemplate = true
        return img
    }

    /// Draws in an 18x18 design grid.
    static func draw(_ ctx: CGContext, off: Bool) {
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.setStrokeColor(NSColor.black.cgColor)

        // laptop base
        ctx.addPath(CGPath(roundedRect: CGRect(x: 1, y: 2.4, width: 16, height: 1.8),
                           cornerWidth: 0.9, cornerHeight: 0.9, transform: nil))
        ctx.fillPath()

        // scallop-shell lid
        let hinge = CGPoint(x: 9, y: 5.0)
        let R: CGFloat = 9.6, a0: CGFloat = .pi * 0.15, a1: CGFloat = .pi * 0.85, lobes: CGFloat = 5
        func edge(_ t: CGFloat, _ k: CGFloat = 1) -> CGPoint {
            let th = a0 + (a1 - a0) * t
            let r = (R - 1.1 * (1 - abs(sin(lobes * .pi * t)))) * k
            return CGPoint(x: hinge.x + r * cos(th), y: hinge.y + r * sin(th))
        }
        let shell = CGMutablePath()
        shell.move(to: hinge)
        for i in 0...120 { shell.addLine(to: edge(CGFloat(i) / 120)) }
        shell.closeSubpath()
        // hinge "ears", classic scallop detail
        shell.move(to: CGPoint(x: hinge.x - 2.2, y: hinge.y - 0.3))
        shell.addLine(to: CGPoint(x: hinge.x + 2.2, y: hinge.y - 0.3))
        shell.addLine(to: CGPoint(x: hinge.x + 1.3, y: hinge.y + 1.8))
        shell.addLine(to: CGPoint(x: hinge.x - 1.3, y: hinge.y + 1.8))
        shell.closeSubpath()
        ctx.addPath(shell)
        ctx.fillPath()

        // ribs cut out between lobes
        ctx.setBlendMode(.clear)
        ctx.setLineCap(.round)
        ctx.setLineWidth(0.85)
        for k in 1..<Int(lobes) {
            let t = CGFloat(k) / lobes
            let th = a0 + (a1 - a0) * t
            ctx.move(to: CGPoint(x: hinge.x + 3.0 * cos(th), y: hinge.y + 3.0 * sin(th)))
            ctx.addLine(to: edge(t, 0.86))
        }
        ctx.strokePath()

        // "off" slash: clear gap, then solid stroke
        if off {
            let a = CGPoint(x: 3, y: 16), b = CGPoint(x: 15, y: 1.5)
            ctx.setLineWidth(2.6)
            ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
            ctx.setBlendMode(.normal)
            ctx.setLineWidth(1.2)
            ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
        }
        ctx.setBlendMode(.normal)
    }
}

/// Monochrome template glyph for "Use Notch Area": screen outline with a notch; when on, the strips beside
/// the notch are filled. Original artwork, 18x18 design grid.
enum NotchGlyph {
    static func image(on: Bool, size: CGFloat = 22) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: rect.width / 18, y: rect.height / 18)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setStrokeColor(NSColor.black.cgColor)
            // Same footprint as ClamIcon: base bar x 1–17 at y 2.4, artwork tops out at ~14.6.
            // laptop base (identical to ClamIcon)
            ctx.addPath(CGPath(roundedRect: CGRect(x: 1, y: 2.4, width: 16, height: 1.8),
                               cornerWidth: 0.9, cornerHeight: 0.9, transform: nil))
            ctx.fillPath()
            // screen outline
            ctx.setLineWidth(1.2)
            ctx.addPath(CGPath(roundedRect: CGRect(x: 2.6, y: 5.4, width: 12.8, height: 8.8),
                               cornerWidth: 1.3, cornerHeight: 1.3, transform: nil))
            ctx.strokePath()
            // notch hanging from the top edge
            ctx.addPath(CGPath(roundedRect: CGRect(x: 7.2, y: 12.2, width: 3.6, height: 2.0),
                               cornerWidth: 0.7, cornerHeight: 0.7, transform: nil))
            ctx.fillPath()
            if on {   // strips beside the notch in use
                ctx.fill(CGRect(x: 3.7, y: 12.4, width: 2.7, height: 1.0))
                ctx.fill(CGRect(x: 11.6, y: 12.4, width: 2.7, height: 1.0))
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

// MARK: - Switch row (menu item view, BetterDisplay-style)

final class SwitchRowView: NSView {
    private let icon = NSImageView()
    private let title: NSTextField
    private let subtitle = NSTextField(labelWithString: "")
    private let toggle = NSSwitch()

    /// Fixed row geometry so every row's switch sits at the same x, whatever the text length.
    static let width: CGFloat = 300, height: CGFloat = 44

    init(title text: String, target: AnyObject, action: Selector) {
        title = NSTextField(labelWithString: text)
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.height))

        icon.contentTintColor = .secondaryLabelColor

        title.font = .menuFont(ofSize: 0)
        subtitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitle.textColor = .secondaryLabelColor
        for label in [title, subtitle] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        toggle.controlSize = .small
        toggle.target = target
        toggle.action = action
        toggle.setContentCompressionResistancePriority(.required, for: .horizontal)
        toggle.setContentHuggingPriority(.required, for: .horizontal)

        let labels = NSStackView(views: [title, subtitle])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1

        for v in [icon, labels, toggle] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            heightAnchor.constraint(equalToConstant: Self.height),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(on: Bool, enabled: Bool, subtitle text: String, image: NSImage) {
        toggle.state = on ? .on : .off
        toggle.isEnabled = enabled
        subtitle.stringValue = text
        icon.image = image
    }
}

// MARK: - Panel guard (thread-safe; read by the background watchdog)

/// Remembers which external monitors were connected when Clammr switched the panel off. The panel must come back
/// as soon as all of them are gone — displays that appear later (macOS's placeholder screen when nothing is left,
/// other tools' virtual screens) do not count. Seen 2026-12-11: unplugging HDMI produced a phantom display.
final class PanelGuard {
    private let lock = NSLock()
    private var armed = false
    private var externalsAtOff = Set<CGDirectDisplayID>()

    func arm(_ externals: [CGDirectDisplayID]) {
        lock.lock(); armed = true; externalsAtOff = Set(externals); lock.unlock()
    }

    func disarm() {
        lock.lock(); armed = false; externalsAtOff = []; lock.unlock()
    }

    /// Panel offline AND (no external at all, OR none of the monitors it was switched off for is online).
    func shouldRestore() -> Bool {
        guard !Displays.builtinOn else { return false }
        let now = Set(Displays.externals())
        if now.isEmpty { return true }
        lock.lock(); defer { lock.unlock() }
        return armed && !externalsAtOff.isEmpty && now.isDisjoint(with: externalsAtOff)
    }
}

// MARK: - Rescue agent (separate process) + emergency hotkey ⌃⌥⌘B

/// `Clammr --rescue`, kept alive by launchd. Independent of the main Clammr process: if that hangs or crashes with
/// the panel off, ⌃⌥⌘B kills it and brings the panel back. See design.md "Rescue agent + emergency hotkey".
enum Rescue {
    static let hotkeyHint = "⌃⌥⌘B"
    private static var hotKeyRef: EventHotKeyRef?
    private static var watchdog: DispatchSourceTimer?
    private static let queue = DispatchQueue(label: "clammr.rescue")

    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        clog("rescue: started pid \(getpid()) \(displayState()) builtinID=\(Displays.builtinID().map(String.init) ?? "none")")
        registerHotKey()

        let src = DispatchSource.makeTimerSource(queue: queue)
        src.schedule(deadline: .now() + 3, repeating: 3, leeway: .seconds(1))
        src.setEventHandler {
            // Only the never-valid states: panel forgotten by WindowServer, or no display at all. Never acts while a
            // real external is connected, so a deliberate panel-off is left alone.
            let id = Displays.builtinID() ?? 1
            guard Displays.isUnknown(id) || Displays.online().isEmpty else { return }
            clog("rescue watchdog: \(displayState()) → enable panel")
            enablePanel()
        }
        src.resume()
        watchdog = src

        app.run()
        exit(0)
    }

    private static func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
            Rescue.trigger()
            return noErr
        }, 1, &spec, nil, nil)
        let hkID = EventHotKeyID(signature: OSType(0x434C_4D52), id: 1)   // 'CLMR'
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(cmdKey | optionKey | controlKey), hkID,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        clog("rescue: hotkey \(hotkeyHint) register status \(status)")
    }

    /// Hotkey: kill every other Clammr process (SIGKILL — a hung app ignores SIGTERM), then bring the panel back.
    static func trigger() {
        clog("rescue: HOTKEY \(hotkeyHint) pressed: \(displayState())")
        queue.async {
            for pid in otherClammrPIDs() {
                kill(pid, SIGKILL)
                clog("rescue: killed Clammr pid \(pid)")
            }
            Thread.sleep(forTimeInterval: 0.5)      // its virtual display (Notch Area) goes away with it
            let ok = enablePanel()
            DispatchQueue.main.async { NSSound(named: ok ? "Glass" : "Basso")?.play() }
        }
    }

    private static func otherClammrPIDs() -> [pid_t] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-x", "Clammr"]
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return out.split(separator: "\n").compactMap { pid_t($0) }.filter { $0 != getpid() }
    }

    @discardableResult
    private static func enablePanel() -> Bool {
        for attempt in 1...3 {
            if Displays.builtinOn { clog("rescue: panel on"); return true }
            Displays.setBuiltin(true)
            Thread.sleep(forTimeInterval: 0.5)
            if !Displays.builtinOn { clog("rescue: enable attempt \(attempt) failed: \(displayState())") }
        }
        let ok = Displays.builtinOn
        clog(ok ? "rescue: panel on" : "rescue: GAVE UP")
        return ok
    }
}

/// Installs/refreshes "Clammr Rescue" and the per-user LaunchAgent that keeps it running.
/// The helper is copied out of Clammr.app to ~/Library/Application Support/Clammr/ so Login Items lists it under its
/// own name and icon (inside Clammr.app it showed up as a second "Clammr"). The copy is refreshed, and the helper
/// restarted, whenever Clammr ships a different helper.
enum RescueAgent {
    static let label = "local.clammr.rescue"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var installedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Clammr/Clammr Rescue.app")
    }

    static func ensureInstalled() {
        let fm = FileManager.default
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Clammr Rescue.app")
        let exeRel = "Contents/MacOS/ClammrRescue"
        guard fm.isExecutableFile(atPath: bundled.appendingPathComponent(exeRel).path) else {
            clog("rescue agent: helper missing in \(bundled.path); not installed")
            return
        }
        let domain = "gui/\(getuid())"

        // Copy (or refresh) the helper when its executable or Info.plist differs from the bundled one.
        func same(_ rel: String) -> Bool {
            guard let a = try? Data(contentsOf: bundled.appendingPathComponent(rel)),
                  let b = try? Data(contentsOf: installedURL.appendingPathComponent(rel)) else { return false }
            return a == b
        }
        var helperUpdated = false
        if !same(exeRel) || !same("Contents/Info.plist") {
            _ = launchctl(["bootout", "\(domain)/\(label)"])        // stop the old helper before replacing it
            try? fm.removeItem(at: installedURL)
            do {
                try fm.createDirectory(at: installedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: bundled, to: installedURL)
                helperUpdated = true
                clog("rescue agent: helper copied to \(installedURL.path)")
            } catch {
                clog("rescue agent: copy failed \(error)")
                return
            }
        }

        let exe = installedURL.appendingPathComponent(exeRel).path
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exe, "--rescue"],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) else { return }
        let current = try? Data(contentsOf: plistURL)
        if current == data && !helperUpdated && launchctl(["print", "\(domain)/\(label)"]) == 0 { return }   // up to date
        try? FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try data.write(to: plistURL) } catch { clog("rescue agent: write failed \(error)"); return }
        _ = launchctl(["bootout", "\(domain)/\(label)"])
        let st = launchctl(["bootstrap", domain, plistURL.path])
        clog("rescue agent: installed for \(exe), bootstrap status \(st)")
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var wantOff = false
    /// True between "switch off" and the delayed panel-off when Notch Area was on (prevents its auto-restart).
    private var pendingOff = false
    private let panelGuard = PanelGuard()
    private var watchdogSource: DispatchSourceTimer?
    private var notchError: String?
    private var pending: DispatchWorkItem?
    private var signalSources: [DispatchSourceSignal] = []
    private weak var builtinRow: SwitchRowView?
    private weak var notchRow: SwitchRowView?
    private let notch = NotchArea()
    private var appActivity: NSObjectProtocol?

    private var keepOff: Bool {
        get { UserDefaults.standard.object(forKey: "keepOff") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepOff") }
    }

    /// User intent for "Use Notch Area"; survives relaunch and panel off/on.
    private var useNotch: Bool {
        get { UserDefaults.standard.bool(forKey: "useNotchArea") }
        set { UserDefaults.standard.set(newValue, forKey: "useNotchArea") }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        clog("launch \(appVersion): \(displayState()) builtinID=\(Displays.builtinID().map(String.init) ?? "none")")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        notch.onChange = { [weak self] in self?.refreshIcon() }
        notch.onError = { [weak self] msg, userInitiated in
            guard let self else { return }
            self.notchError = msg
            self.refreshIcon()
            if userInitiated { self.showAlert("Use Notch Area", msg) }   // never modal for automatic failures
        }
        refreshIcon()

        let me = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback({ _, flags, ctx in
            guard !flags.contains(.beginConfigurationFlag), let ctx else { return }
            let app = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { app.scheduleReconcile() }
        }, me)

        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { NSApp.terminate(nil) }
            s.resume()
            signalSources.append(s)
        }

        // Never-a-black-screen defences (design.md "Never a black screen").
        // App Nap would delay the timers below on this windowless app; this does not block system sleep.
        appActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                            reason: "Clammr restores the built-in display when needed")
        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(self, selector: #selector(willSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(didWake(_:)), name: NSWorkspace.screensDidWakeNotification, object: nil)
        startWatchdog()
        RescueAgent.ensureInstalled()          // separate process with the ⌃⌥⌘B emergency hotkey

        if useNotch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, Displays.builtinOn, !self.wantOff, !self.pendingOff, self.notch.canAutoEnable else { return }
                self.notch.enable(userInitiated: false)
            }
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        notch.disable(sync: true)
        if wantOff && !Displays.builtinOn { Displays.setBuiltin(true) }
    }

    // MARK: never a black screen

    /// Switch the panel off and remember which monitors it was switched off for.
    @discardableResult
    private func turnPanelOff() -> Bool {
        let ext = Displays.externals()
        guard !ext.isEmpty else { return false }
        let ok = Displays.setBuiltin(false)
        if ok { panelGuard.arm(ext); wantOff = true }
        return ok
    }

    /// Watchdog on its own queue, every 2 s: independent of the main thread (a modal dialog or a busy main
    /// thread cannot stop it) and of display-change notifications.
    private func startWatchdog() {
        let src = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "clammr.watchdog"))
        src.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        src.setEventHandler { [weak self] in
            guard let self, self.panelGuard.shouldRestore() else { return }
            clog("watchdog: \(displayState()) → restore panel")
            for attempt in 1...3 {
                Displays.setBuiltin(true)
                Thread.sleep(forTimeInterval: 0.4)      // background queue: safe to wait here
                if Displays.builtinOn { break }
                clog("watchdog: attempt \(attempt) failed: \(displayState())")
            }
            guard Displays.builtinOn else { clog("watchdog: GAVE UP"); return }
            self.panelGuard.disarm()
            DispatchQueue.main.async { self.wantOff = false; self.refreshIcon() }
        }
        src.resume()
        watchdogSource = src
    }

    /// Bring the panel back, verify, retry up to 3 times.
    private func restoreBuiltin(attempt: Int = 1) {
        clog("restoreBuiltin attempt \(attempt): \(displayState())")
        if Displays.builtinOn { wantOff = false; panelGuard.disarm(); refreshIcon(); return }
        Displays.setBuiltin(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            clog("restoreBuiltin after attempt \(attempt): \(displayState())")
            if Displays.builtinOn || attempt >= 3 {
                if !Displays.builtinOn { clog("restoreBuiltin: GAVE UP, built-in still off") } else { self.panelGuard.disarm() }
                self.wantOff = false
                self.refreshIcon()
            } else {
                self.restoreBuiltin(attempt: attempt + 1)
            }
        }
    }

    /// Never sleep with the panel off: if the external is gone on wake, the panel is simply on.
    /// With "Keep Off After Wake" and an external still there, reconcile() turns it off again after wake.
    @objc private func willSleep(_ note: Notification) {
        clog("willSleep: wantOff=\(wantOff) \(displayState())")
        guard wantOff, !Displays.builtinOn else { return }
        Displays.setBuiltin(true)
        if !keepOff { wantOff = false }
    }

    @objc private func didWake(_ note: Notification) {
        clog("\(note.name.rawValue): \(displayState())")
        reconcile()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.reconcile() }
    }

    // MARK: display change handling

    private func scheduleReconcile() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reconcile() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func reconcile() {
        clog("reconcile: wantOff=\(wantOff) notch=\(notch.phase) \(displayState())")
        // Notch Area first: never leave a virtual screen holding windows without the panel.
        switch notch.phase {
        case .on, .starting:
            if !Displays.builtinOn { notch.disable() } else { notch.refreshOverlayFrame() }
        case .off:
            if useNotch && Displays.builtinOn && !wantOff && !pendingOff && notch.canAutoEnable {
                notch.enable(userInitiated: false)   // panel back (lid opened / switched on)
            }
        }

        let externals = Displays.externals()
        if panelGuard.shouldRestore() {
            restoreBuiltin()                   // monitors gone: never leave the user with no screen
        } else if wantOff && keepOff && !pendingOff && Displays.builtinOn && !externals.isEmpty {
            notch.disable()
            turnPanelOff()                     // macOS re-enabled panel after wake/lid
        }
        refreshIcon()
    }

    private func refreshIcon() {
        let on = Displays.builtinOn
        let ext = Displays.externals().count

        let extText = "\(ext) external display\(ext == 1 ? "" : "s")"
        builtinRow?.set(on: on,
                        enabled: !(on && ext == 0),   // can't switch off without an external display
                        subtitle: on && ext == 0 ? "Connect an external display first" : "\(on ? "On" : "Off") · \(extText)",
                        image: ClamIcon.image(off: !on, size: 22))

        let (nOn, nEnabled, nText): (Bool, Bool, String) = {
            switch notch.phase {
            case .on: return (true, true, "On · strip beside notch in use")
            case .starting: return (true, false, "Starting…")
            case .off:
                if !on { return (false, false, "Built-in display is off") }
                if !NotchArea.builtinHasNotch() { return (false, false, "No notch at this resolution") }
                if !NotchArea.hasPermission { return (false, true, "Needs Screen Recording access") }
                if notchError != nil { return (false, true, "Off · last start failed") }
                return (false, true, "Off")
            }
        }()
        notchRow?.set(on: nOn, enabled: nEnabled, subtitle: nText, image: NotchGlyph.image(on: nOn))

        statusItem.button?.image = ClamIcon.image(off: !on)
        statusItem.button?.setAccessibilityLabel(on ? "Clammr: built-in display on" : "Clammr: built-in display off")
    }

    private func showAlert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: "Clammr \(appVersion)", action: nil, keyEquivalent: "")
        header.attributedTitle = NSAttributedString(string: "Clammr \(appVersion)",
            attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let bView = SwitchRowView(title: "Built-in Display", target: self, action: #selector(switchChanged(_:)))
        let bItem = NSMenuItem()
        bItem.view = bView
        builtinRow = bView
        menu.addItem(bItem)

        let nView = SwitchRowView(title: "Use Notch Area", target: self, action: #selector(notchSwitchChanged(_:)))
        let nItem = NSMenuItem()
        nItem.view = nView
        notchRow = nView
        menu.addItem(nItem)
        refreshIcon()
        menu.addItem(.separator())

        let hint = NSMenuItem(title: "Emergency restore: \(Rescue.hotkeyHint)", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)

        let keep = NSMenuItem(title: "Keep Off After Wake/Reconnect", action: #selector(toggleKeepOff), keyEquivalent: "")
        keep.target = self
        keep.state = keepOff ? .on : .off
        menu.addItem(keep)

        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        let about = NSMenuItem(title: "About Clammr", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        let gh = NSMenuItem(title: "View on GitHub", action: #selector(openGitHub), keyEquivalent: "")
        gh.target = self
        menu.addItem(gh)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit (restores display)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func switchChanged(_ sender: NSSwitch) {
        if sender.state == .off {
            guard Displays.builtinOn, !Displays.externals().isEmpty else { return refreshIcon() }
            if notch.phase != .off {
                // Tear down Notch Area first; disable the panel once the layout has settled. pendingOff stops
                // reconcile() from restarting Notch Area (or applying keep-off) in between.
                pendingOff = true
                notch.disable()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self else { return }
                    self.pendingOff = false
                    if Displays.builtinOn { self.turnPanelOff() }
                    self.refreshIcon()
                }
                return refreshIcon()
            }
            turnPanelOff()
        } else if !Displays.builtinOn {
            Displays.setBuiltin(true)          // reconcile() re-enables Notch Area if wanted
            wantOff = false
            panelGuard.disarm()
        }
        refreshIcon()
    }

    @objc private func notchSwitchChanged(_ sender: NSSwitch) {
        if sender.state == .on {
            useNotch = true
            notchError = nil
            notch.enable(userInitiated: true)
        } else {
            useNotch = false
            notch.disable()
        }
        refreshIcon()
    }

    @objc private func toggleKeepOff() { keepOff.toggle() }

    @objc private func openGitHub() { NSWorkspace.shared.open(repoURL) }

    @objc private func showAbout() {
        let credits = NSMutableAttributedString(
            string: "Clamshell mode without closing the lid.\n\n",
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                         .foregroundColor: NSColor.labelColor])
        credits.append(NSAttributedString(string: repoURL.absoluteString.replacingOccurrences(of: "https://", with: ""),
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .link: repoURL]))
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        credits.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: credits.length))

        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Clammr",
            .credits: credits,
        ])
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showAlert("Launch at Login failed",
                      "\(error.localizedDescription)\nAdd Clammr manually in System Settings → General → Login Items.")
        }
    }
}

if CommandLine.arguments.contains("--rescue") || Bundle.main.bundleIdentifier == "local.clammr.rescue" {
    Rescue.run()                               // separate process kept alive by launchd; never returns
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
