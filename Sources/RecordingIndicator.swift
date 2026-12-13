import AppKit
import AVFoundation
import ApplicationServices

/// Accessibility uses a top-left origin. AppKit uses the bottom of the primary display.
struct DictationPlacement {
    let frame: CGRect
    let centerX: CGFloat

    static func appKitFrame(_ window: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: window.minX, y: primaryTop - window.maxY, width: window.width, height: window.height)
    }

    static func accessibilityFrame(_ element: AXUIElement) -> CGRect? {
        var position = CGPoint.zero, size = CGSize.zero
        var point: CFTypeRef?, dimensions: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &point) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &dimensions) == .success,
              let point, let dimensions, CFGetTypeID(point) == AXValueGetTypeID(),
              CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(point as! AXValue, .cgPoint, &position),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    @MainActor static func capture(_ pid: pid_t?) -> DictationPlacement? {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return nil }
        if let pid, AXIsProcessTrusted(), let window = FocusedEditTarget.focusedWindow(in: AXUIElementCreateApplication(pid)),
           let bounds = accessibilityFrame(window) {
            let rect = appKitFrame(bounds, primaryTop: primary.frame.maxY)
            let overlaps = screens.map { ($0.visibleFrame, $0.visibleFrame.intersection(rect)) }
            if let (frame, part) = overlaps.filter({ !$0.1.isEmpty }).max(by: {
                $0.1.width * $0.1.height < $1.1.width * $1.1.height
            }) {
                return DictationPlacement(frame: frame, centerX: part.midX)
            }
        }
        let frame = (screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? primary).visibleFrame
        return DictationPlacement(frame: frame, centerX: frame.midX)
    }

    func origin(width: CGFloat, bottom: CGFloat) -> CGPoint {
        CGPoint(x: max(frame.minX, min(frame.maxX - width, centerX - width / 2)), y: frame.minY + bottom)
    }
}

/// Physical Fn transitions are flagsChanged events. A tap candidate never commits audio.
struct GlobeGesture {
    enum Action: Equatable { case none, prepareHold, discardTap, latch, finish, cancel }
    private var pressed: TimeInterval?
    private var firstTap: TimeInterval?
    private(set) var latched = false
    static let tapDuration = 0.23
    static let doubleTapGap = 0.36

    mutating func transition(down: Bool, time: TimeInterval) -> Action {
        if down {
            guard pressed == nil else { return .none }
            if latched {
                self = GlobeGesture()
                return .finish
            }
            pressed = time
            defer { firstTap = nil }
            if let firstTap, (0...Self.doubleTapGap).contains(time - firstTap) {
                latched = true
                return .latch
            }
            return .prepareHold
        }
        guard let start = pressed else { return .none }
        pressed = nil
        if latched { return .none }
        if time - start <= Self.tapDuration {
            firstTap = time
            return .discardTap
        }
        return .finish
    }

    mutating func interrupt(recording: Bool = false) -> Action {
        guard !latched, !recording else { return .none }
        let action: Action = pressed == nil ? .none : .cancel
        self = GlobeGesture()
        return action
    }
}

/// An envelope in dB makes quiet speech visible. Only the latest peak crosses threads.
final class MicrophoneLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: CGFloat = 0

    static func normalized(_ rms: Float) -> CGFloat {
        let decibels = 20 * log10(max(rms, 0.000001))
        return CGFloat(min(1, max(0, (decibels + 66) / 54)))
    }

    func ingest(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        var energy: Float = 0
        let count = Int(buffer.frameLength)
        for index in 0..<count { energy += samples[index] * samples[index] }
        let level = Self.normalized(sqrt(energy / Float(count)))
        lock.lock()
        peak = max(level, peak)
        lock.unlock()
    }

    func take() -> CGFloat {
        lock.lock()
        defer { lock.unlock() }
        let level = peak
        peak = 0
        return level
    }
}

/// Fixed bar positions. A sudden peak can change the tallest bar by at most one point.
struct MeterResponse {
    static let interval: TimeInterval = 0.2
    private(set) var level: CGFloat = 0

    mutating func update(_ peak: CGFloat) {
        let change = (peak - level) * 0.26
        level += min(0.10, max(-0.075, change))
    }

    func height(at index: Int) -> CGFloat {
        let weights: [CGFloat] = [1, 0.62, 0.78, 0.45, 0.65, 0.44, 0.25, 0.15]
        return 3 + 10 * level * weights[abs(index - 7)]
    }
}

@MainActor
final class MeterView: NSView {
    static let size = NSSize(width: 144, height: 36)
    private var response = MeterResponse()
    private var handsFree = false

    func reset(handsFree: Bool) {
        self.handsFree = handsFree
        response = MeterResponse()
        needsDisplay = true
    }

    func append(_ level: CGFloat) {
        response.update(level)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 18, yRadius: 18)
        NSColor(srgbRed: 0.055, green: 0.066, blue: 0.085, alpha: 0.96).setFill()
        pill.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        pill.lineWidth = 1
        pill.stroke()
        let mint = NSColor(srgbRed: 0.39, green: 0.95, blue: 0.78, alpha: 1)
        mint.setFill()
        if handsFree {
            let loop = NSBezierPath(roundedRect: NSRect(x: 15, y: 16, width: 8, height: 10), xRadius: 4, yRadius: 4)
            mint.setStroke()
            loop.lineWidth = 1.8
            loop.stroke()
            NSBezierPath(roundedRect: NSRect(x: 12.5, y: 10, width: 13, height: 9), xRadius: 2, yRadius: 2).fill()
            NSColor.black.withAlphaComponent(0.8).setFill()
            NSBezierPath(ovalIn: NSRect(x: 18, y: 13, width: 2, height: 3)).fill()
        } else {
            mint.withAlphaComponent(0.17).setFill()
            NSBezierPath(ovalIn: NSRect(x: 11, y: 10, width: 16, height: 16)).fill()
            mint.setFill()
            NSBezierPath(ovalIn: NSRect(x: 15, y: 14, width: 8, height: 8)).fill()
        }
        ("LD" as NSString).draw(at: NSPoint(x: 31, y: 10), withAttributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .bold), .foregroundColor: mint
        ])
        NSColor.white.withAlphaComponent(0.78).setFill()
        for index in 0..<15 {
            let height = response.height(at: index)
            let rect = NSRect(x: 60 + CGFloat(index) * 4.75, y: bounds.midY - height / 2,
                              width: 2.75, height: height)
            NSBezierPath(roundedRect: rect, xRadius: 1.375, yRadius: 1.375).fill()
        }
    }
}

@MainActor
final class RecordingIndicator {
    private let meter = MeterView(frame: NSRect(origin: .zero, size: MeterView.size))
    private let panel = NSPanel(contentRect: NSRect(origin: .zero, size: MeterView.size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private var timer: Timer?

    init() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = meter
    }

    func move(to placement: DictationPlacement?) {
        guard let placement else { return }
        panel.setFrameOrigin(placement.origin(width: MeterView.size.width, bottom: 14))
    }

    func show(level: MicrophoneLevel, handsFree: Bool, placement: DictationPlacement?) {
        hide()
        guard let placement else { return }
        move(to: placement)
        meter.reset(handsFree: handsFree)
        panel.orderFrontRegardless()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let tick = Timer(timeInterval: MeterResponse.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.meter.append(level.take()) }
        }
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        panel.orderOut(nil)
    }
}
