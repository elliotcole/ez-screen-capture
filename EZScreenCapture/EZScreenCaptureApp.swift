import AppKit
import SwiftUI
import Combine

@main
struct EZScreenCaptureApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        NSLog("EZScreenCapture launched — PID %d", ProcessInfo.processInfo.processIdentifier)
    }

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var isRecording: Bool = false
    var stopRecording: (() -> Void)?
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let appModel = AppModel.shared
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var recordingStateCancellable: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(handleStatusItemClick)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        popover.behavior = .transient
        popover.contentSize = NSSize(width: 300, height: 430)
        popover.contentViewController = NSHostingController(
            rootView: MenuBarView()
        )

        recordingStateCancellable = appModel.$isRecording
            .receive(on: RunLoop.main)
            .sink { [weak self] isRecording in
                self?.updateStatusButton(isRecording: isRecording)
            }
        updateStatusButton(isRecording: appModel.isRecording)
    }

    @objc private func handleStatusItemClick() {
        if appModel.isRecording {
            appModel.stopRecording?()
            closePopover()
            return
        }
        togglePopover()
    }

    private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func closePopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    private func updateStatusButton(isRecording: Bool) {
        guard let button = statusItem.button else { return }
        let imageName = isRecording ? "stop.fill" : "record.circle"
        button.image = NSImage(systemSymbolName: imageName, accessibilityDescription: nil)
        button.contentTintColor = isRecording ? .systemRed : nil
        button.toolTip = isRecording ? "Stop Recording" : "EZ Screen Capture"
    }
}
