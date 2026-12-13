import AppKit
import AVFoundation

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

    mutating func interrupt() -> Action {
        guard !latched else { return .none }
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

@MainActor
final class MeterView: NSView {
    static let size = NSSize(width: 114, height: 36)
    private var levels = Array(repeating: CGFloat.zero, count: 15)
    private var envelope: CGFloat = 0
    private var handsFree = false

    func reset(handsFree: Bool) {
        self.handsFree = handsFree
        levels = levels.map { _ in 0 }
        envelope = 0
        needsDisplay = true
    }

    func append(_ level: CGFloat) {
        envelope = max(level, envelope * 0.64)
        levels.removeFirst()
        levels.append(envelope)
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
        for (index, value) in levels.enumerated() {
            let height = 3 + value * 19
            let rect = NSRect(x: 32 + CGFloat(index) * 4.75, y: bounds.midY - height / 2,
                              width: 2.75, height: height)
            NSColor.white.withAlphaComponent(0.50 + value * 0.5).setFill()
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

    func show(level: MicrophoneLevel, handsFree: Bool) {
        hide()
        guard let screen = NSScreen.main else { return }
        panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - MeterView.size.width / 2,
                                     y: screen.visibleFrame.minY + 14))
        meter.reset(handsFree: handsFree)
        panel.orderFrontRegardless()
        let tick = Timer(timeInterval: 1.0 / 24, repeats: true) { [weak self] _ in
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
