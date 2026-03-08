import AppKit
import SwiftUI

// MARK: - Shared state

final class OverlayController: ObservableObject {
    enum Mode { case hidden, selection, recording }

    @Published var mode: Mode = .hidden
    /// Selection rect in SwiftUI window-local coordinates (top-left origin, y downward).
    @Published var rect: CGRect = .zero
    var aspectRatio: CGFloat = 16 / 9
    var preset: RecordingPreset?

    func showSelection(screenSize: CGSize, preset: RecordingPreset) {
        self.preset      = preset
        self.aspectRatio = CGFloat(preset.width) / CGFloat(preset.height)
        mode = .selection

        // Default selection: 60 % of the screen's limiting dimension, centred.
        let maxW = screenSize.width  * 0.6
        let maxH = screenSize.height * 0.6
        let w: CGFloat
        let h: CGFloat
        if aspectRatio >= 1 {       // landscape
            w = min(maxW, maxH * aspectRatio)
            h = w / aspectRatio
        } else {                    // portrait (Reels, Threads)
            h = min(maxH, maxW / aspectRatio)
            w = h * aspectRatio
        }
        rect = CGRect(x: (screenSize.width - w) / 2,
                      y: (screenSize.height - h) / 2,
                      width: w, height: h)
    }

    func confirmSelection() { mode = .hidden }                  // keep rect
    func cancelSelection()  { mode = .hidden; rect = .zero }    // discard rect
    func startRecording()   { mode = .recording }
    func hide()             { mode = .hidden }
}

// MARK: - NSWindow

final class CaptureOverlayWindow: NSWindow {
    static let shared = CaptureOverlayWindow()
    let controller = OverlayController()

    private init() {
        super.init(contentRect: NSScreen.main?.frame ?? .zero,
                   styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)) - 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: SelectionOverlayView(ctrl: controller))
    }

    // Required so the window can receive key events (for Escape).
    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancel() } else { super.keyDown(with: event) }
    }

    func showSelection(preset: RecordingPreset) {
        guard let screen = NSScreen.main else { return }
        setFrame(screen.frame, display: false)
        ignoresMouseEvents = false
        controller.showSelection(screenSize: screen.frame.size, preset: preset)
        makeKeyAndOrderFront(nil)   // also makes Escape work
    }

    func showRecording() {
        guard controller.rect != .zero else { return }
        ignoresMouseEvents = true
        controller.startRecording()
        orderFrontRegardless()
    }

    func cancel() {
        NSCursor.arrow.set()
        controller.cancelSelection()
        orderOut(nil)
    }

    func confirm() {
        NSCursor.arrow.set()
        controller.confirmSelection()
        orderOut(nil)
    }

    func hide() {
        NSCursor.arrow.set()
        controller.hide()
        orderOut(nil)
    }

    /// The rect to pass to SCStreamConfiguration.sourceRect (top-left origin, points).
    var captureRect: CGRect { controller.rect }
}

// MARK: - SwiftUI overlay view

struct SelectionOverlayView: View {
    @ObservedObject var ctrl: OverlayController

    /// Captured at the very first .onChanged of a drag; cleared in .onEnded.
    /// @State persists across SwiftUI redraws safely — only one gesture active at a time.
    @State private var gestureBase: CGRect? = nil

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                switch ctrl.mode {
                case .hidden:    EmptyView()
                case .selection: selectionLayer(size: geo.size)
                                 controlBar
                case .recording: recordingBorder()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A single DragGesture on the full overlay dispatches based on where the
            // drag started — avoids SwiftUI's unreliable per-view gesture routing on macOS.
            .contentShape(Rectangle())
            .gesture(selectionGesture(size: geo.size))
        }
    }

    // MARK: Selection layer

    @ViewBuilder
    private func selectionLayer(size: CGSize) -> some View {
        let r = ctrl.rect

        // ── Darkened surround with transparent hole over the selection ──
        Color.black.opacity(0.45)
            .reverseMask {
                Rectangle()
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
            }
            .allowsHitTesting(false)

        // ── Interior hover zone — cursor management only, no gesture ──
        Rectangle()
            .fill(Color.white.opacity(0.001))
            .frame(width: max(1, r.width - 32), height: max(1, r.height - 32))
            .position(x: r.midX, y: r.midY)
            .onHover { inside in inside ? NSCursor.openHand.push() : NSCursor.pop() }

        // ── Visual border (no hit testing) ──
        Rectangle()
            .strokeBorder(Color.white.opacity(0.9), lineWidth: 1.5)
            .frame(width: r.width, height: r.height)
            .position(x: r.midX, y: r.midY)
            .allowsHitTesting(false)

        // ── Corner handles — visual + hover cursor only; gesture is on the parent.
        //    Explicit calls (not ForEach) avoid SwiftUI's closure-capture issue.
        cornerHandle(.topLeft,     r: r)
        cornerHandle(.topRight,    r: r)
        cornerHandle(.bottomLeft,  r: r)
        cornerHandle(.bottomRight, r: r)

        // ── Info label ──
        if let preset = ctrl.preset {
            VStack(spacing: 2) {
                Text("\(preset.platform.rawValue) · \(preset.name)").fontWeight(.medium)
                Text("\(preset.width) × \(preset.height)").foregroundStyle(.secondary)
            }
            .font(.caption)
            .foregroundColor(.white)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
            .position(x: r.midX, y: max(22, r.minY - 26))
            .allowsHitTesting(false)
        }
    }

    // MARK: Recording border

    @ViewBuilder
    private func recordingBorder() -> some View {
        let r = ctrl.rect
        if r != .zero {
            Color.black.opacity(0.18)
                .reverseMask {
                    Rectangle()
                        .frame(width: r.width, height: r.height)
                        .position(x: r.midX, y: r.midY)
                }
                .allowsHitTesting(false)

            Rectangle()
                .strokeBorder(Color.white.opacity(0.82), lineWidth: 2)
                .frame(width: r.width, height: r.height)
                .position(x: r.midX, y: r.midY)
                .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
                .allowsHitTesting(false)
        }
    }

    // MARK: Control bar

    private var controlBar: some View {
        HStack(spacing: 16) {
            Button("Cancel") { CaptureOverlayWindow.shared.cancel() }
                .buttonStyle(.plain)
                .foregroundColor(.white.opacity(0.8))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))

            Spacer()

            Text("Drag inside to move  ·  Drag corners to resize  ·  Esc to cancel")
                .font(.caption)
                .foregroundColor(.white.opacity(0.7))

            Spacer()

            Button("Done") { CaptureOverlayWindow.shared.confirm() }
                .buttonStyle(.plain)
                .foregroundColor(.white)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Color.blue, in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
        .padding(.bottom, 36)
    }

    // MARK: Corner handles

    enum Corner { case topLeft, topRight, bottomLeft, bottomRight }

    @ViewBuilder
    private func cornerHandle(_ corner: Corner, r: CGRect) -> some View {
        Circle()
            .fill(Color.white)
            .shadow(color: .black.opacity(0.4), radius: 2, x: 0, y: 1)
            .frame(width: 16, height: 16)
            .position(handlePos(corner: corner, r: r))
            .onHover { inside in inside ? NSCursor.crosshair.push() : NSCursor.pop() }
            // No .gesture() here — the parent's unified gesture handles drags.
    }

    private func handlePos(corner: Corner, r: CGRect) -> CGPoint {
        switch corner {
        case .topLeft:     CGPoint(x: r.minX, y: r.minY)
        case .topRight:    CGPoint(x: r.maxX, y: r.minY)
        case .bottomLeft:  CGPoint(x: r.minX, y: r.maxY)
        case .bottomRight: CGPoint(x: r.maxX, y: r.maxY)
        }
    }

    // MARK: Unified drag gesture

    /// The operation the current drag is performing (determined from start location).
    private enum DragOp { case move, resize(Corner) }

    /// Single gesture on the full overlay. On the first event of each drag we
    /// inspect v.startLocation to decide whether this is a move or a corner resize,
    /// then apply that same operation for every subsequent .onChanged event.
    private func selectionGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in
                guard ctrl.mode == .selection else { return }
                // Capture the starting rect once per drag stroke.
                if gestureBase == nil { gestureBase = ctrl.rect }
                guard let base = gestureBase else { return }

                // Derive the operation from where the drag started (constant per stroke).
                switch dragOperation(for: v.startLocation, r: base) {
                case .move:
                    ctrl.rect = base
                        .offsetBy(dx: v.translation.width, dy: v.translation.height)
                        .clamped(to: size)
                case .resize(let corner):
                    ctrl.rect = resized(base: base, corner: corner,
                                        delta: v.translation, size: size)
                case nil:
                    break   // drag started outside the selection — ignore
                }
            }
            .onEnded { _ in gestureBase = nil }
    }

    /// Returns the drag operation for a point, or nil if the point is outside the
    /// selection (so drags in the dark surround do nothing).
    private func dragOperation(for loc: CGPoint, r: CGRect) -> DragOp? {
        let hitRadius: CGFloat = 16
        if loc.distance(to: CGPoint(x: r.minX, y: r.minY)) <= hitRadius { return .resize(.topLeft) }
        if loc.distance(to: CGPoint(x: r.maxX, y: r.minY)) <= hitRadius { return .resize(.topRight) }
        if loc.distance(to: CGPoint(x: r.minX, y: r.maxY)) <= hitRadius { return .resize(.bottomLeft) }
        if loc.distance(to: CGPoint(x: r.maxX, y: r.maxY)) <= hitRadius { return .resize(.bottomRight) }
        if r.contains(loc) { return .move }
        return nil
    }

    /// Resize by moving one corner while keeping the opposite corner fixed,
    /// then snap height to preserve the preset aspect ratio.
    private func resized(base: CGRect, corner: Corner,
                         delta: CGSize, size: CGSize) -> CGRect {
        let ar    = ctrl.aspectRatio
        let minW  = max(80, 80 * ar)
        var newX  = base.minX
        var newY  = base.minY
        let newW: CGFloat

        switch corner {
        case .bottomRight:
            newW = max(minW, base.width + delta.width)
            // top-left stays fixed → newX, newY unchanged
        case .bottomLeft:
            newW = max(minW, base.width - delta.width)
            newX = base.maxX - newW             // right edge stays fixed
        case .topRight:
            newW = max(minW, base.width + delta.width)
            newY = base.maxY - newW / ar        // bottom edge stays fixed
        case .topLeft:
            newW = max(minW, base.width - delta.width)
            newX = base.maxX - newW             // right edge stays fixed
            newY = base.maxY - newW / ar        // bottom edge stays fixed
        }

        let newH = newW / ar
        return CGRect(x: newX, y: newY, width: newW, height: newH).clamped(to: size)
    }
}

// MARK: - Helpers

extension CGRect {
    func clamped(to size: CGSize) -> CGRect {
        let w = min(width,  size.width)
        let h = min(height, size.height)
        let x = max(0, min(origin.x, size.width  - w))
        let y = max(0, min(origin.y, size.height - h))
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat {
        let dx = x - other.x
        let dy = y - other.y
        return sqrt(dx * dx + dy * dy)
    }
}

private extension View {
    func reverseMask<M: View>(@ViewBuilder _ mask: () -> M) -> some View {
        self.mask(
            ZStack {
                Rectangle()
                mask().blendMode(.destinationOut)
            }
            .compositingGroup()
        )
    }
}
