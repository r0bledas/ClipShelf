import AppKit
import ApplicationServices
import Carbon
import ClipShelfCore
import Foundation

@MainActor
public final class AutoPasteService {
    public static let shared = AutoPasteService()

    private var hasPromptedAccessibilityThisSession = false

    private init() {}

    public func isAccessibilityTrusted(promptIfNeeded: Bool = false) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: promptIfNeeded] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Writes `item` to the system pasteboard without triggering a duplicate capture.
    public func copyToPasteboard(
        _ item: ClipboardItem,
        storage: SQLiteStorage,
        plainTextOnly: Bool = false,
        markInternal: Bool = true
    ) {
        let pb = NSPasteboard.general
        pb.clearContents()

        switch item.kind {
        case .text, .color:
            if !plainTextOnly, let rtfData = item.rtfData {
                pb.setData(rtfData, forType: .rtf)
            }
            if let text = item.plainText ?? item.colorHex {
                pb.setString(text, forType: .string)
            }
        case .link:
            if let urlStr = item.urlString {
                pb.setString(urlStr, forType: .string)
                if !plainTextOnly, let url = URL(string: urlStr) {
                    pb.setString(url.absoluteString, forType: .URL)
                }
            }
        case .image:
            if let filename = item.imageFilename {
                let url = storage.blobURL(for: filename)
                if let png = try? Data(contentsOf: url) {
                    pb.setData(png, forType: .png)
                    if let image = NSImage(data: png), let tiff = image.tiffRepresentation {
                        pb.setData(tiff, forType: .tiff)
                    }
                } else if let image = NSImage(contentsOf: url), let tiff = image.tiffRepresentation {
                    pb.setData(tiff, forType: .tiff)
                }
            }
        case .file:
            if plainTextOnly {
                pb.setString(item.filePaths.joined(separator: "\n"), forType: .string)
            } else {
                let urls = item.filePaths.map { URL(fileURLWithPath: $0) }
                let nsURLs = urls.map { $0 as NSURL }
                pb.writeObjects(nsURLs)

                // Match Finder's pasteboard behavior: provide a plain-text fallback for text-only fields,
                // and for single image files also provide image bytes so browsers/Electron apps paste the image.
                if urls.count == 1, let singleURL = urls.first {
                    let ext = singleURL.pathExtension.lowercased()
                    let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "bmp"]
                    if imageExts.contains(ext), FileManager.default.fileExists(atPath: singleURL.path) {
                        if ext == "png", let pngData = try? Data(contentsOf: singleURL) {
                            pb.setData(pngData, forType: .png)
                        } else if let img = NSImage(contentsOf: singleURL), let tiff = img.tiffRepresentation {
                            if let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                                pb.setData(png, forType: .png)
                            }
                            pb.setData(tiff, forType: .tiff)
                        }
                    }
                }
                let fallbackNames = urls.map { $0.lastPathComponent }.joined(separator: "\n")
                if !fallbackNames.isEmpty {
                    pb.setString(fallbackNames, forType: .string)
                }
            }
        }

        if markInternal {
            pb.setData(Data(), forType: NSPasteboard.PasteboardType("com.clipshelf.internal"))
        }
    }

    /// Copies the item, hides the shelf, reactivates the previous app, plays the paste sound,
    /// and dispatches a synthetic ⌘V if Accessibility permission is granted.
    public func paste(
        _ item: ClipboardItem,
        storage: SQLiteStorage,
        targetApp: NSRunningApplication?,
        plainTextOnly: Bool = false,
        soundEnabled: Bool,
        dismissShelf: () -> Void
    ) {
        copyToPasteboard(item, storage: storage, plainTextOnly: plainTextOnly, markInternal: true)
        SoundEffectPlayer.shared.playPaste(enabled: soundEnabled)
        dismissShelf()

        // Because ShelfPanel is a `.nonactivatingPanel`, targetApp is usually already active!
        // Only perform app activation handoff if targetApp actually lost active status.
        let activeTarget = (targetApp?.isTerminated == false) ? targetApp : nil
        if let activeTarget, !activeTarget.isActive {
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: activeTarget)
            }
            activeTarget.activate(options: [])
        } else if activeTarget == nil {
            NSApp.hide(nil)
        }

        let shouldPrompt = !hasPromptedAccessibilityThisSession
        guard isAccessibilityTrusted(promptIfNeeded: shouldPrompt) else {
            hasPromptedAccessibilityThisSession = true
            return
        }

        // Fast path: targetApp is already active — fire ⌘V almost immediately (15ms) after orderOut.
        guard let activeTarget, !activeTarget.isActive else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) {
                Self.postCommandV()
            }
            return
        }

        let targetPID = activeTarget.processIdentifier
        var didFire = false
        var observer: NSObjectProtocol?

        let fireOnce: @MainActor () -> Void = {
            guard !didFire else { return }
            didFire = true
            if let obs = observer {
                NSWorkspace.shared.notificationCenter.removeObserver(obs)
                observer = nil
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
                Self.postCommandV()
            }
        }

        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier == targetPID {
                Task { @MainActor in fireOnce() }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
            fireOnce()
        }
    }

    private static func postCommandV() {
        // Use `.privateState` so live physical modifiers (e.g. Shift from Shift+Return or ⌘1..⌘9)
        // never leak into the synthetic ⌘V chord.
        let source = CGEventSource(stateID: .privateState)
        let keyV = CGKeyCode(kVK_ANSI_V)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}
