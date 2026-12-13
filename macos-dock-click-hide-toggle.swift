#!/usr/bin/env swift
import Cocoa
import ApplicationServices
import Dispatch

func log(_ message: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    fputs("\(timestamp) \(message)\n", stderr)
}

func fail(_ message: String) -> Never {
    log(message)
    exit(1)
}

let usage = "Usage: macos-dock-click-hide-toggle <start|--version|--help>"

guard CommandLine.arguments.count == 2 else { fail(usage) }
switch CommandLine.arguments[1] {
case "-h", "--help":
    print("""
    \(usage)

      start      Run in the foreground until Ctrl+C.
      --version  Print the current version.
      --help, -h Show this help.

    Manage the background service with Homebrew (never use sudo):
      brew services start bdombro/macos-dock-click-hide-toggle/macos-dock-click-hide-toggle
      brew services stop bdombro/macos-dock-click-hide-toggle/macos-dock-click-hide-toggle
      brew services list

    Click the frontmost app's Dock icon to hide it. Other Dock clicks,
    modified clicks, and drags retain their normal behavior.
    Requires Accessibility permission on each Mac.
    """)
    exit(0)
case "--version":
    guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
        fail("Version metadata is missing. Build the executable with scripts/build.ts.")
    }
    print(version)
    exit(0)
case "start":
    break
default:
    fail(usage)
}

final class DockClickHandler {
    var tap: CFMachPort?
    var candidate: NSRunningApplication?
    var pendingMouseDown: CGEvent?
    var consumedDockApplicationURL: URL?
    var lastAccessibilityError: AXError?

    func normalizeConsumedDockClick(_ event: CGEvent, dockURL: URL?) -> Bool {
        guard event.getIntegerValueField(.mouseEventClickState) > 1,
              let consumedDockApplicationURL,
              dockURL == consumedDockApplicationURL else { return false }
        // The previous Dock click was consumed, so let a rapid repeat toggle the app.
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        return true
    }

    func replayMouseDown(proxy: CGEventTapProxy) {
        if let pendingMouseDown {
            pendingMouseDown.tapPostEvent(proxy)
        }
        pendingMouseDown = nil
        candidate = nil
    }

    func report(_ error: AXError) {
        guard error != .success, error != .noValue,
              error != lastAccessibilityError else { return }
        lastAccessibilityError = error
        log("Cannot inspect the Dock (Accessibility error \(error.rawValue)). Check Accessibility permission.")
    }

    func applicationURL(at point: CGPoint) -> URL? {
        guard let dock = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.dock"
        ).first else { return nil }
        let application = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.1)
        var element: AXUIElement?
        let hitError = AXUIElementCopyElementAtPosition(
            application, Float(point.x), Float(point.y), &element
        )
        guard hitError == .success, let element else {
            report(hitError)
            return nil
        }

        var subrole: CFTypeRef?
        let subroleError = AXUIElementCopyAttributeValue(
            element, kAXSubroleAttribute as CFString, &subrole
        )
        guard subroleError == .success else {
            if subroleError != .attributeUnsupported { report(subroleError) }
            return nil
        }
        guard subrole as? String == "AXApplicationDockItem" else { return nil }

        var value: CFTypeRef?
        let urlError = AXUIElementCopyAttributeValue(
            element, kAXURLAttribute as CFString, &value
        )
        guard urlError == .success else {
            report(urlError)
            return nil
        }
        guard let url = value as? URL, url.isFileURL else {
            log("The Dock application icon did not expose a file URL.")
            return nil
        }
        return url.resolvingSymlinksInPath().standardizedFileURL
    }

    func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let unchanged = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            candidate = nil
            pendingMouseDown = nil
            consumedDockApplicationURL = nil
            log("Dock event tap was disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input"); re-enabling it.")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return unchanged
        }
        if type == .leftMouseDragged {
            replayMouseDown(proxy: proxy)
            return unchanged
        }

        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        guard event.flags.intersection(modifiers).isEmpty else {
            if type == .leftMouseDown {
                consumedDockApplicationURL = nil
            }
            replayMouseDown(proxy: proxy)
            return unchanged
        }

        if type == .leftMouseDown {
            candidate = nil
            pendingMouseDown = nil
            let dockURL = applicationURL(at: event.location)
            if !normalizeConsumedDockClick(event, dockURL: dockURL) {
                consumedDockApplicationURL = nil
            }
            // Capture before the Dock can activate a different app.
            guard let frontmost = NSWorkspace.shared.frontmostApplication,
                  !frontmost.isHidden,
                  let bundleURL = frontmost.bundleURL,
                  dockURL ==
                    bundleURL.resolvingSymlinksInPath().standardizedFileURL else {
                return unchanged
            }
            guard let copy = event.copy() else {
                log("Cannot buffer the Dock mouse-down event.")
                return unchanged
            }
            candidate = frontmost
            pendingMouseDown = copy
            return nil
        } else if type == .leftMouseUp {
            if consumedDockApplicationURL != nil {
                _ = normalizeConsumedDockClick(
                    event,
                    dockURL: applicationURL(at: event.location)
                )
            }
            defer {
                candidate = nil
                pendingMouseDown = nil
            }
            guard let application = candidate,
                  !application.isTerminated,
                  let bundleURL = application.bundleURL,
                  applicationURL(at: event.location) ==
                    bundleURL.resolvingSymlinksInPath().standardizedFileURL else {
                replayMouseDown(proxy: proxy)
                return unchanged
            }
            let target = AXUIElementCreateApplication(application.processIdentifier)
            let hideError = AXUIElementSetAttributeValue(
                target, kAXHiddenAttribute as CFString, kCFBooleanTrue
            )
            guard hideError == .success else {
                log("Could not hide \(application.localizedName ?? "the application") (Accessibility error \(hideError.rawValue)).")
                replayMouseDown(proxy: proxy)
                return unchanged
            }
            // The Dock must see neither half, or it can activate the app or open its menu.
            consumedDockApplicationURL = bundleURL
                .resolvingSymlinksInPath()
                .standardizedFileURL
            return nil
        }
        return unchanged
    }
}

let handler = DockClickHandler()
func startMonitoring() {
    log("Accessibility approved; creating the Dock mouse event tap.")
    let events: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue)
        | (1 << CGEventType.leftMouseUp.rawValue)
        | (1 << CGEventType.leftMouseDragged.rawValue)
    guard let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: events,
        callback: { proxy, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            return Unmanaged<DockClickHandler>.fromOpaque(context)
                .takeUnretainedValue().handle(proxy: proxy, type: type, event: event)
        },
        userInfo: Unmanaged.passUnretained(handler).toOpaque()
    ) else {
        fail("Cannot monitor Dock clicks. Check Accessibility access for your terminal or the installed executable.")
    }
    handler.tap = tap
    guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
        fail("Cannot create the Dock event run-loop source.")
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    log("Dock click-to-hide is running (pid \(getpid())). Press Ctrl+C to stop.")
}

let application = NSApplication.shared
guard application.setActivationPolicy(.accessory) else {
    fail("Cannot initialize the background AppKit application.")
}
log("Starting Dock click-to-hide (pid \(getpid())).")
let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
var accessibilityTrusted = AXIsProcessTrustedWithOptions(options as CFDictionary)
var waitingForInitialApproval = !accessibilityTrusted
if accessibilityTrusted {
    startMonitoring()
} else {
    log("Waiting for Accessibility approval. Allow this executable (or your terminal when running there) in System Settings > Privacy & Security > Accessibility / Device Control and Data Access. Press Ctrl+C to cancel.")
}
Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
    let trusted = AXIsProcessTrusted()
    if trusted != accessibilityTrusted {
        log("Accessibility access \(trusted ? "restored" : "removed").")
        accessibilityTrusted = trusted
        if trusted && waitingForInitialApproval {
            waitingForInitialApproval = false
            startMonitoring()
        }
    }
}
Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
    log("Heartbeat: running (pid \(getpid()), Accessibility \(AXIsProcessTrusted() ? "approved" : "not approved")).")
}

let terminatingSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP]
var signalSources: [DispatchSourceSignal] = []
for terminatingSignal in terminatingSignals {
    signal(terminatingSignal, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: terminatingSignal, queue: .main)
    source.setEventHandler {
        log("Received termination signal \(terminatingSignal); stopping (pid \(getpid())).")
        application.terminate(nil)
    }
    source.resume()
    signalSources.append(source)
}
application.run()
