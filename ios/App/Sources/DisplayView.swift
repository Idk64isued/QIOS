import Metal
import QuartzCore
import SwiftUI
import UIKit

/// Puts guest frames on screen through Metal: each frame is copied once into a shared guest-sized texture, then a
/// render pass draws it into a drawable the size of the layer on screen, sampled nearest, so the pixels stay crisp
/// however far the picture is scaled up (Settings › Sharp pixels). Letting Core Animation scale a guest-sized
/// drawable instead smoothed it — "sharp" barely showed, worst of all in the full-screen Immersive view where the
/// upscale is largest. The old CGImage-per-frame path copied the frame twice on the main thread besides.
///
/// `targetPixels` is the drawable's pixel size, which the view keeps equal to its own on-screen pixels; the aspect
/// fit (black bars, nearest scaling) is done here in the render pass rather than by the layer.
final class MetalPresenter {
    let layer = CAMetalLayer()
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    /// The nearest-sampling upscale pass. Nil only if it could not be built, when present() falls back to scaling a
    /// guest-sized drawable through Core Animation (soft, but a picture rather than nothing).
    private let pipeline: MTLRenderPipelineState?
    private var textures: [MTLTexture] = []
    private var next = 0
    private(set) var newest: MTLTexture?
    /// Frames on the GPU; a frame that arrives while three still are is skipped rather than waited for.
    private let inFlight = DispatchSemaphore(value: 3)

    /// The drawable's pixel size: the layer's own size on screen, set by the view as it lays out. In the fallback
    /// path the drawable is the guest's size instead, so this is ignored there.
    var targetPixels = CGSize(width: 320, height: 480) {
        didSet { if pipeline != nil, targetPixels.width > 0, targetPixels.height > 0 { layer.drawableSize = targetPixels } }
    }

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        pipeline = Self.buildPipeline(device: device)
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false   // the drawable is a render target (and a blit destination in the fallback)
        layer.isOpaque = true           // the guest's fourth byte is padding, not alpha
        layer.maximumDrawableCount = 3
        if pipeline != nil { layer.drawableSize = targetPixels }
    }

    /// A fullscreen triangle whose fragment samples the guest texture nearest. Built from inline Metal source so no
    /// .metal file or default library is needed.
    private static func buildPipeline(device: MTLDevice) -> MTLRenderPipelineState? {
        let source = """
            #include <metal_stdlib>
            using namespace metal;
            struct VOut { float4 pos [[position]]; float2 uv; };
            vertex VOut ltm_vertex(uint vid [[vertex_id]]) {
                float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
                VOut o;
                o.pos = float4(p[vid], 0.0, 1.0);
                o.uv = float2((p[vid].x + 1.0) * 0.5, (1.0 - p[vid].y) * 0.5);
                return o;
            }
            fragment float4 ltm_fragment(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
                constexpr sampler s(mag_filter::nearest, min_filter::linear, address::clamp_to_edge);
                return tex.sample(s, in.uv);
            }
            """
        guard let library = try? device.makeLibrary(source: source, options: nil),
            let vertex = library.makeFunction(name: "ltm_vertex"),
            let fragment = library.makeFunction(name: "ltm_fragment")
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// One BGRA frame, rows packed. False if it could not be shown (the caller keeps the old picture).
    func present(_ pixels: UnsafeRawPointer, width: Int, height: Int) -> Bool {
        guard inFlight.wait(timeout: .now()) == .success else { return false }
        if textures.first.map({ $0.width != width || $0.height != height }) ?? true {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            d.storageMode = .shared
            d.usage = [.shaderRead]
            textures = (0..<3).compactMap { _ in device.makeTexture(descriptor: d) }
            if pipeline == nil { layer.drawableSize = CGSize(width: width, height: height) }
            newest = nil
        }
        guard textures.count == 3 else { inFlight.signal(); return false }
        let texture = textures[next]
        next = (next + 1) % 3
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: width * 4)
        newest = texture
        guard layer.drawableSize.width > 0, layer.drawableSize.height > 0,
            let drawable = layer.nextDrawable(), let commands = queue.makeCommandBuffer()
        else { inFlight.signal(); return false }
        let drawn: Bool
        if let pipeline {
            // Clear the drawable black, then draw the guest picture aspect-fit inside it, nearest-sampled.
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            pass.colorAttachments[0].storeAction = .store
            if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
                let dw = Double(drawable.texture.width), dh = Double(drawable.texture.height)
                let scale = min(dw / Double(width), dh / Double(height))
                let vw = Double(width) * scale, vh = Double(height) * scale
                encoder.setViewport(MTLViewport(
                    originX: (dw - vw) / 2, originY: (dh - vh) / 2, width: vw, height: vh, znear: 0, zfar: 1))
                encoder.setRenderPipelineState(pipeline)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                encoder.endEncoding()
                drawn = true
            } else {
                drawn = false
            }
        } else if let blit = commands.makeBlitCommandEncoder() {
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1), to: drawable.texture,
                      destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            drawn = true
        } else {
            drawn = false
        }
        guard drawn else { inFlight.signal(); return false }
        let semaphore = inFlight
        commands.addCompletedHandler { _ in semaphore.signal() }
        commands.present(drawable)
        commands.commit()
        return true
    }

    /// The newest frame as an image (screenshots, reports).
    func snapshot() -> CGImage? {
        guard let texture = newest else { return nil }
        let w = texture.width, h = texture.height
        var data = Data(count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                texture.getBytes(base, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
        }
        return DisplayUIView.image(data, width: w, height: h)
    }
}

/// The emulated screen. Polls the emulator's newest frame on a display link (the library hands back a pointer
/// plus a serial, and says "nothing new" cheaply) and turns touches into normalised screen coordinates.
/// Also exports the newest frame as an image (for screenshots) and puts focus back on the hardware-keyboard bridge
/// whenever the user taps the screen, so a connected keyboard keeps going.
final class DisplayUIView: UIView {
    /// How far the picture turns inside the screen, in clockwise quarter turns (DeviceControls.quarterTurns sets it):
    /// the device's frame stays where it is and only its screen turns, so a landscape app reads upright, fitted into
    /// the screen's shape. Touches are turned back before they reach the guest.
    static var turns = 0 {
        didSet { if oldValue != turns { NotificationCenter.default.post(name: turnsChanged, object: nil) } }
    }
    static let turnsChanged = Notification.Name("LightTouchScreenTurns")

    /// How far the picture is magnified inside the screen: 1 fits, above that it is larger than the view and can
    /// be moved around with three fingers.
    ///
    /// Not a pinch. One finger and two belong to the device itself -- a pinch has to reach Photos, Safari and Maps
    /// on the emulated screen rather than zoom this app's view of it -- so the guest claims at most two touches and
    /// the third is free. Zoom is chosen from the menu and the view is moved with three fingers.
    /// Off. It went into DP 4 to be looked at and it was not liked, so the menu entries and the three-finger
    /// gesture are both gone and the picture always fits. Everything below still works and is still compiled;
    /// turning this back on brings it back whole, for whenever there is a better answer for an iPad on a phone.
    static var zoomEnabled = false
    static var zoom: CGFloat = 1 {
        didSet { if oldValue != zoom { NotificationCenter.default.post(name: turnsChanged, object: nil) } }
    }
    static let zoomSteps: [CGFloat] = [1, 1.25, 1.5, 2, 3]

    /// The quarter-turn from the panel's scan to the upright device, clockwise, owed before anything the user or
    /// the guest asks for. A panel scans out the one way it is mounted, whatever way the device is held, and the
    /// guest lays its UI out inside that. The iPad's is mounted landscape (1024x768) and its portrait SpringBoard
    /// arrives with the status bar along the panel's left edge, so its picture owes a quarter turn clockwise to
    /// stand upright in a portrait shell; the iPods and iPhones scan 320x480 upright and owe none. The 3D view has
    /// always done this for itself (Model3D.surfaceRotation), which is why the iPad read right there and sideways
    /// in every other view.
    ///
    /// UIKit picks the turn from the panel's shape, not the board: it swaps the display's bounds and sets the main
    /// screen's orientation only when the panel is wider than tall, so a square or taller panel gets the UI as
    /// scanned. One rule, the same one the 3D view and the Mac app use (Board.guestTurn). Read from the frames
    /// themselves rather than the board, because the scan is what the guest actually laid its UI out in: the
    /// machine list arrives from the emulator library at run time and isn't always there when a view appears, and
    /// a panel sized by hand has no board to ask.
    static func panelTurn(forScan scan: CGSize) -> Int { scan.width > scan.height ? 1 : 0 }

    var qemu: QemuRuntime?
    /// Settings › Sharp pixels: the guest's pixels scaled up as crisp squares (nearest) rather than smoothed.
    nonisolated static var sharpPixels: Bool { UserDefaults.standard.object(forKey: "sharpPixels") as? Bool ?? true }
    /// Draws the frames when Metal is there (always, on a phone that runs this); else frames are layer contents.
    private let metal: MetalPresenter?
    /// The picture, turned inside this view; the view itself never turns, so UIKit's touch coordinates stay plain.
    private let screen: CALayer
    /// The turn asked for (DisplayUIView.turns), upright-relative.
    private var requestedTurns = 0
    /// The panel's own mounting, from the newest frame's shape.
    private var panelTurns = 0
    /// What the picture is actually drawn at, and what touches are turned back by.
    private var shownTurns: Int { ((requestedTurns + panelTurns) % 4 + 4) % 4 }
    /// Where the magnified picture has been moved to, from the middle.
    private var panOffset: CGPoint = .zero
    weak var keyboardBridge: UIView?
    private var link: CADisplayLink?
    private var serial: UInt64 = 0
    private var imageSize = CGSize(width: 320, height: 480)
    /// The newest guest frame as a CGImage, kept for screenshots (the framework's own buffer is recycled, so this
    /// holds its own copy). Made when asked for, on the Metal path.
    private var latestImage: CGImage?
    var latestFrame: CGImage? { metal != nil ? metal?.snapshot() : latestImage }

    override init(frame: CGRect) {
        let presenter = MetalPresenter()
        metal = presenter
        screen = presenter?.layer ?? CALayer()
        super.init(frame: frame)
        backgroundColor = .black
        // A magnified picture is larger than this view; without this it would spill over whatever sits around it.
        // At the fitted size the layer matches the view exactly, so this changes nothing until it is zoomed.
        clipsToBounds = true
        screen.contentsGravity = .resizeAspect
        applyFilter()
        layer.addSublayer(screen)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: UserDefaults.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: AutoCool.changed, object: nil)
        requestedTurns = Self.turns
        NotificationCenter.default.addObserver(self, selector: #selector(screenTurnsChanged), name: Self.turnsChanged, object: nil)
        // Two fingers, so a pinch lands on the device's own screen (Photos, Safari, Maps) instead of zooming
        // this app's view of it.
        isMultipleTouchEnabled = true
        // Which leaves the third finger free: three of them move a magnified picture around. The guest's own
        // touches are cancelled when this takes over, and touchesCancelled lets its fingers go.
        if Self.zoomEnabled {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
            pan.minimumNumberOfTouches = 3
            pan.maximumNumberOfTouches = 3
            addGestureRecognizer(pan)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func applyFilter() {
        let filter: CALayerContentsFilter = Self.sharpPixels ? .nearest : .linear
        if screen.magnificationFilter != filter { screen.magnificationFilter = filter }
        screen.minificationFilter = .linear
    }

    @objc private func settingsChanged() {
        DispatchQueue.main.async { [weak self] in self?.applyFilter(); self?.applyFrameRate() }
    }

    /// Settings › Cool mode, or AutoCool while the phone is hot, asks for thirty frames a second (the guest's own
    /// screen runs at 30 Hz then too).
    private func applyFrameRate() {
        let cool = UserDefaults.standard.bool(forKey: "coolMode") || AutoCool.shared.cooling
        let rate = CAFrameRateRange(minimum: cool ? 20 : 30, maximum: cool ? 30 : 60, preferred: cool ? 30 : 60)
        link?.preferredFrameRateRange = rate
    }

    @objc private func screenTurnsChanged() {
        requestedTurns = Self.turns
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.35)
        layoutScreen()
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutScreen()
        CATransaction.commit()
    }

    /// The picture's layer: its long side along the view's when turned sideways, then turned into place. On the Metal
    /// path the layer fills the view and its drawable is sized to the view's own pixels (the render pass aspect-fits
    /// inside); the layer's own content filter only matters on the CGImage fallback.
    /// How far the picture may be moved before its edge would come inside the view.
    private func clampedPan(_ p: CGPoint) -> CGPoint {
        let overX = max(0, (bounds.width * Self.zoom - bounds.width) / 2)
        let overY = max(0, (bounds.height * Self.zoom - bounds.height) / 2)
        return CGPoint(x: min(max(p.x, -overX), overX), y: min(max(p.y, -overY), overY))
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        guard Self.zoom > 1 else { return }
        let moved = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        panOffset = clampedPan(CGPoint(x: panOffset.x + moved.x, y: panOffset.y + moved.y))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutScreen()
        CATransaction.commit()
    }

    private func layoutScreen() {
        let sideways = shownTurns % 2 != 0
        let magnify = Self.zoom
        screen.bounds = CGRect(x: 0, y: 0, width: sideways ? bounds.height : bounds.width,
                               height: sideways ? bounds.width : bounds.height)
        if magnify == 1 { panOffset = .zero }
        panOffset = clampedPan(panOffset)
        screen.position = CGPoint(x: bounds.midX + panOffset.x, y: bounds.midY + panOffset.y)
        var shape = CGAffineTransform(rotationAngle: CGFloat(shownTurns) * .pi / 2)
        if magnify != 1 { shape = shape.scaledBy(x: magnify, y: magnify) }
        screen.setAffineTransform(shape)
        let scale = window?.screen.scale ?? UIScreen.main.scale
        screen.contentsScale = scale
        // Drawn at the size it is shown at, so magnifying sharpens rather than stretches -- but only so far, since
        // the drawable is real GPU memory and this phone is already holding a whole emulated one.
        let drawn = scale * min(magnify, 2)
        metal?.targetPixels = CGSize(width: screen.bounds.width * drawn, height: screen.bounds.height * drawn)
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil else { return }
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
        applyFrameRate()
    }

    nonisolated static func image(_ data: Data, width w: Int, height h: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider, decode: nil,
            shouldInterpolate: !sharpPixels, intent: .defaultIntent)
    }

    @objc private func tick() {
        guard let qemu else { return }
        var pixels: UnsafeRawPointer?
        var w: Int32 = 0, h: Int32 = 0
        let shown = serial
        guard qemu.frame(&pixels, &w, &h, &serial), let pixels, w > 0, h > 0 else { return }
        let width = Int(w), height = Int(h)
        // The panel's mounting, from the scan itself: the iPad's is landscape, so its picture stands a quarter turn
        // from upright before anything the user or the guest asks for. Checked before the frame is handed over, so
        // none is ever drawn at the wrong turn.
        let panel = Self.panelTurn(forScan: CGSize(width: width, height: height))
        if panel != panelTurns {
            panelTurns = panel
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layoutScreen()
            CATransaction.commit()
        }
        // Copied only when the recorder can take it (ScreenRecorder.reserveFrame): no 2.4 MB copy for a frame it skips.
        if let recorder = ScreenRecorder.active, recorder.width == width, recorder.height == height, recorder.reserveFrame() {
            recorder.append(bgra: Data(bytes: pixels, count: width * height * 4), width: width, height: height, reserved: true)
        }
        if let metal {
            // Not shown (the GPU still had three frames): ask for this one again next tick.
            guard metal.present(pixels, width: width, height: height) else { serial = shown; return }
        } else {
            let data = Data(bytes: pixels, count: width * height * 4)   // BGRA, copied: the buffer is recycled
            guard let image = Self.image(data, width: width, height: height) else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            screen.contents = image
            CATransaction.commit()
            latestImage = image
        }
        imageSize = CGSize(width: width, height: height)
        PerfStats.frames += 1
        if PerfStats.frames == 1 {
            LTMLog.note(
                "first guest frame \(w)x\(h)\(metal != nil ? ", Metal" : "")"
                    + (panelTurns != 0 ? ", panel mounted sideways: turned a quarter clockwise to stand upright" : ""))
        }
    }

    /// Where the aspect-fit image sits inside the picture's (unturned) layer.
    private var imageRect: CGRect {
        let b = screen.bounds
        let scale = min(b.width / imageSize.width, b.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (b.width - size.width) / 2, y: (b.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// A point in this view, in the picture's own coordinates: turned back by the screen's turns about the centre.
    private func unturned(_ p: CGPoint) -> CGPoint {
        let a = CGFloat(shownTurns) * .pi / 2
        let dx = (p.x - bounds.midX - panOffset.x) / Self.zoom
        let dy = (p.y - bounds.midY - panOffset.y) / Self.zoom
        let x = dx * cos(a) + dy * sin(a), y = -dx * sin(a) + dy * cos(a)
        return CGPoint(x: x + screen.bounds.width / 2, y: y + screen.bounds.height / 2)
    }

    private func send(_ touch: UITouch, phase: Int32, slot: Int = 0) {
        guard let qemu else { return }
        let r = imageRect, p = unturned(touch.location(in: self))
        let nx = min(max((p.x - r.minX) / r.width, 0), 1), ny = min(max((p.y - r.minY) / r.height, 0), 1)
        if phase == 0 { sayTouch(touch.location(in: self), p, r, nx, ny, slot: slot) }
        qemu.touch(Int32(slot), phase, nx, ny)
    }

    /// How many touch-downs have been described, per picture shape.
    ///
    /// The first version of this had one cap for the whole process, and the first app to be tapped spent all of
    /// it: Office Jerk used 24 of 24 in its opening minute and Kitten Cat Simulator, the app the line was written
    /// for, produced not one. Budget per shape instead -- the shape is what the line is about, and it changes
    /// when the app does -- so every app that draws differently gets its own allowance.
    private static var touchesSaid: [String: Int] = [:]
    /// A hard stop across all shapes, so a session that rotates endlessly cannot fill the log.
    private static var touchesSaidTotal = 0
    /// Clamped away from the edge, so a tap at the far edge of a letterboxed picture is visible as one.
    private static var touchesClamped = 0

    /// What a tap turned into on its way to the guest.
    ///
    /// There was no touch line anywhere in the log, which meant a tap that lands in the wrong place and a tap the
    /// app ignores looked identical from the outside -- and Kitten Cat Simulator takes no taps on its start screen
    /// while Pocket God, which presents the same 960x640 against the same 640x960 panel, takes them fine. Those
    /// two differ in something this line will show: the turn, the picture's shape, where it sits in the view, and
    /// the pair actually sent.
    private func sayTouch(_ raw: CGPoint, _ p: CGPoint, _ r: CGRect,
                          _ nx: CGFloat, _ ny: CGFloat, slot: Int) {
        // A tap outside the picture is clamped to its edge, which silently turns a miss into a hit on the border.
        // Worth counting separately: a run where every tap is clamped is a picture the view thinks is elsewhere.
        let outside = p.x < r.minX || p.x > r.maxX || p.y < r.minY || p.y > r.maxY
        if outside { Self.touchesClamped += 1 }
        let shape = "\(Int(imageSize.width))x\(Int(imageSize.height))t\(shownTurns)"
        guard Self.touchesSaidTotal < 120, (Self.touchesSaid[shape] ?? 0) < 12 else { return }
        Self.touchesSaid[shape, default: 0] += 1
        Self.touchesSaidTotal += 1
        LTMLog.note(String(
            format: "touch: slot %d down at %.0f,%.0f in the view, %.0f,%.0f in the picture; "
                + "turns %d, picture %.0fx%.0f shown at %.0f,%.0f size %.0fx%.0f; sent %.4f,%.4f%@",
            slot, raw.x, raw.y, p.x, p.y, shownTurns,
            imageSize.width, imageSize.height, r.minX, r.minY, r.width, r.height, nx, ny,
            outside ? " (OUTSIDE the picture, clamped to its edge; \(Self.touchesClamped) so far)" : ""))
    }

    /// Which finger is which. The guest takes two slots; the first touch down owns slot 0 and the second owns
    /// slot 1, and they keep those slots until they lift, so a pinch stays a pinch.
    private var slots: [UITouch?] = [nil, nil]

    private func slot(for touch: UITouch, claiming: Bool) -> Int? {
        if let index = slots.firstIndex(where: { $0 === touch }) { return index }
        guard claiming, let free = slots.firstIndex(where: { $0 == nil }) else { return nil }
        slots[free] = touch
        if free == 1 { qemu?.manualTouch2?(true) }
        return free
    }

    private func release(_ touch: UITouch) {
        guard let index = slots.firstIndex(where: { $0 === touch }) else { return }
        slots[index] = nil
        if index == 1 { qemu?.manualTouch2?(false) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let index = slot(for: touch, claiming: true) else {
                // Both slots are taken, so this touch goes nowhere. The guest takes two and no more, so a third
                // finger landing here is ordinary -- but a slot held by a touch that ended and was never released
                // would drop every touch from here on, and that is indistinguishable from the outside without
                // this line.
                if Self.touchesSaidTotal < 120 {
                    Self.touchesSaidTotal += 1
                    LTMLog.note("touch: dropped -- both guest slots are already claimed"
                        + (slots.contains(where: { $0?.phase == .ended || $0?.phase == .cancelled })
                           ? ", and one of them is held by a touch that has already ended" : ""))
                }
                continue
            }
            send(touch, phase: 0, slot: index)
        }
        // Any tap puts focus back on the hardware-keyboard bridge, so a connected keyboard keeps typing into the guest.
        keyboardBridge?.becomeFirstResponder()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let index = slot(for: touch, claiming: false) else { continue }
            send(touch, phase: 1, slot: index)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            if let index = slot(for: touch, claiming: false) { send(touch, phase: 2, slot: index) }
            release(touch)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }
}

struct DisplayView: UIViewRepresentable {
    let qemu: QemuRuntime?
    /// A hidden text field that catches hardware-keyboard keys and sends them to the guest agent (optional).
    let keyboardBridge: UIView?

    init(qemu: QemuRuntime?, keyboardBridge: UIView? = nil) {
        self.qemu = qemu
        self.keyboardBridge = keyboardBridge
    }

    func makeUIView(context: Context) -> DisplayUIView {
        let v = DisplayUIView()
        v.qemu = qemu
        v.keyboardBridge = keyboardBridge
        return v
    }
    func updateUIView(_ view: DisplayUIView, context: Context) {
        view.qemu = qemu
        view.keyboardBridge = keyboardBridge
    }
}

/// Finds the DisplayUIView inside a SwiftUI host view and hands back its newest frame.
enum DisplaySnapshot {
    /// The flat screen's or the 3D model's (GuestFrameSource), whichever the device is shown with.
    @MainActor
    static func latestFrame(inside root: UIView) -> CGImage? {
        func walk(_ v: UIView) -> GuestFrameSource? {
            if let d = v as? GuestFrameSource { return d }
            for child in v.subviews { if let d = walk(child) { return d } }
            return nil
        }
        return walk(root)?.latestFrame
    }
}
