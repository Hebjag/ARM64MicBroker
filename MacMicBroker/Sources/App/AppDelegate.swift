import AppKit
import AVFoundation
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var stateMenuItem: NSMenuItem!
    private var micPermissionMenuItem: NSMenuItem!

    private var recorder: AudioRecorderService?
    private var server: SignalRServer?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBar()
        setupSignalHandlers()

        do {
            let rec = try AudioRecorderService()
            rec.onRecordingStateChanged = { [weak self] isRecording in
                self?.updateRecordingUI(isRecording)
            }
            self.recorder = rec

            let srv = SignalRServer(recorder: rec, host: "127.0.0.1", port: 5000)
            try srv.start()
            self.server = srv
        } catch {
            showStartupErrorAndQuit(error)
            return
        }

        requestMicrophoneAccessIfNeeded()
        updatePermissionUI()
    }

    func applicationWillTerminate(_ notification: Notification) {
        shutdownBroker()
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        updateRecordingUI(recorder?.isRecording ?? false)
        updatePermissionUI()
    }

    // MARK: - Menu Bar Setup

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon(isRecording: false)

        let menu = NSMenu()
        menu.delegate = self

        let titleItem = NSMenuItem(
            title: "Swift Mac Mic Broker (127.0.0.1:5000)",
            action: nil,
            keyEquivalent: ""
        )
        titleItem.isEnabled = false
        menu.addItem(titleItem)

        stateMenuItem = NSMenuItem(title: "Status: Running", action: nil, keyEquivalent: "")
        stateMenuItem.isEnabled = false
        menu.addItem(stateMenuItem)

        micPermissionMenuItem = NSMenuItem(
            title: "Microphone: Checking...",
            action: #selector(openMicrophoneSettings),
            keyEquivalent: ""
        )
        micPermissionMenuItem.target = self
        menu.addItem(micPermissionMenuItem)

        menu.addItem(NSMenuItem.separator())

        let stopItem = NSMenuItem(
            title: "Stop & Quit",
            action: #selector(stopAndQuit),
            keyEquivalent: "q"
        )
        stopItem.target = self
        menu.addItem(stopItem)

        statusItem.menu = menu
    }

    private func updateRecordingUI(_ isRecording: Bool) {
        updateStatusIcon(isRecording: isRecording)
        stateMenuItem?.title = isRecording ? "Status: Recording..." : "Status: Running (Idle)"
    }

    private func updateStatusIcon(isRecording: Bool) {
        guard let button = statusItem?.button else { return }
        let symbolName = isRecording ? "mic.circle.fill" : "mic.fill"
        if let image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: "Swift Mac Mic Broker"
        ) {
            image.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.title = isRecording ? "REC" : "Mic"
        }
        button.toolTip = isRecording
            ? "Swift Mac Mic Broker (Recording)"
            : "Swift Mac Mic Broker (127.0.0.1:5000)"
    }

    private func updatePermissionUI() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            micPermissionMenuItem.title = "Microphone: Permitted"
            micPermissionMenuItem.isEnabled = false
        case .notDetermined:
            micPermissionMenuItem.title = "Microphone: Prompt Pending"
            micPermissionMenuItem.isEnabled = false
        case .denied, .restricted:
            micPermissionMenuItem.title = "Microphone: Denied (Open System Settings...)"
            micPermissionMenuItem.isEnabled = true
        @unknown default:
            micPermissionMenuItem.title = "Microphone: Unknown"
            micPermissionMenuItem.isEnabled = false
        }
    }

    private func requestMicrophoneAccessIfNeeded() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.updatePermissionUI()
                }
            }
        }
    }

    @objc private func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func stopAndQuit() {
        shutdownBroker()
        NSApp.terminate(nil)
    }

    private func shutdownBroker() {
        recorder?.stopRecording()
        server?.stop()
        server = nil
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private func showStartupErrorAndQuit(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Swift Mac Mic Broker"
        alert.informativeText = """
        Could not start Swift Mac Mic Broker:

        \(error.localizedDescription)

        Make sure no other DeviceBroker is using port 5000.
        """
        alert.addButton(withTitle: "OK")
        alert.runModal()
        NSApp.terminate(nil)
    }

    private func setupSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            self?.stopAndQuit()
        }
        intSource.resume()
        sigIntSource = intSource

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            self?.stopAndQuit()
        }
        termSource.resume()
        sigTermSource = termSource
    }
}
