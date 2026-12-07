// src/ui/Clipboard.swift
// The system clipboard. SwiftUI has no API for it (apps reach for UIPasteboard
// or NSPasteboard directly); an omni app cannot, so this is omni's own.
import Foundation
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#elseif os(macOS)
import AppKit
#elseif os(Android)
import CAndroid
#elseif os(Windows)
import WinSDK
#endif

public enum Clipboard {
    /// Replaces what is on the clipboard with `text`. `sensitive` is for secrets
    /// (codes, account numbers): on iOS it stays off Universal Clipboard and is
    /// gone after a minute; Android 13+ hides it from the copy preview; macOS
    /// marks it concealed and transient so clipboard managers skip it. Ignored
    /// elsewhere.
    @MainActor public static func copy(_ text: String, sensitive: Bool = false) {
        #if os(iOS)
        if sensitive {
            UIPasteboard.general.setItems(
                [[UTType.plainText.identifier: text]],
                options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
        } else {
            UIPasteboard.general.string = text
        }
        #elseif os(macOS)
        let board = NSPasteboard.general
        board.clearContents()
        if sensitive {
            // nspasteboard.org markers that clipboard managers honour.
            let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
            let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
            board.declareTypes([.string, concealed, transient], owner: nil)
            board.setString("", forType: concealed)
            board.setString("", forType: transient)
        }
        board.setString(text, forType: .string)
        #elseif os(Android)
        omni_jni_copy_text(OmniAndroid.env, text, sensitive ? 1 : 0)
        #elseif os(Windows)
        WindowsClipboard.copy(text)
        #else
        Omni.log("Clipboard is not supported on this platform yet")
        #endif
    }

    /// A number that changes each time anything is copied, here or in another app, read
    /// without the paste prompt: to read the clipboard only once it has changed. iOS and
    /// macOS; nil elsewhere.
    @MainActor public static var changeCount: Int? {
        #if os(iOS)
        return UIPasteboard.general.changeCount
        #elseif os(macOS)
        return NSPasteboard.general.changeCount
        #else
        return nil
        #endif
    }

    /// Whether the clipboard holds text, asked without the paste prompt on iOS.
    @MainActor public static var hasText: Bool {
        #if os(iOS)
        return UIPasteboard.general.hasStrings
        #else
        return string != nil
        #endif
    }

    /// The clipboard's text, if it holds any. Reading it may show the system's
    /// paste prompt on iOS.
    @MainActor public static var string: String? {
        #if os(iOS)
        return UIPasteboard.general.string
        #elseif os(macOS)
        return NSPasteboard.general.string(forType: .string)
        #elseif os(Android)
        guard let text = omni_jni_pasted_text(OmniAndroid.env) else { return nil }
        defer { free(text) }
        return String(cString: text)
        #elseif os(Windows)
        return WindowsClipboard.string
        #else
        return nil
        #endif
    }
}

#if os(Windows)
/// CF_UNICODETEXT through the Win32 clipboard: a moveable global block of
/// UTF-16 with its NUL, handed to the clipboard, which then owns it.
@MainActor
enum WindowsClipboard {
    static func copy(_ text: String) {
        let units = Array(text.utf16) + [0]
        // A window to own it: opened with none, EmptyClipboard leaves the
        // clipboard ownerless and SetClipboardData then fails.
        guard OpenClipboard(WinSurface.main?.hwnd) else { return }
        defer { CloseClipboard() }
        EmptyClipboard()
        let bytes = units.count * MemoryLayout<UInt16>.size
        guard let block = GlobalAlloc(UINT(GMEM_MOVEABLE), SIZE_T(bytes)) else { return }
        guard let target = GlobalLock(block) else { GlobalFree(block); return }
        units.withUnsafeBytes { target.copyMemory(from: $0.baseAddress!, byteCount: bytes) }
        GlobalUnlock(block)
        // On success the clipboard owns the block; on failure it's still ours.
        if SetClipboardData(UINT(CF_UNICODETEXT), block) == nil { GlobalFree(block) }
    }

    static var string: String? {
        guard OpenClipboard(nil) else { return nil }
        defer { CloseClipboard() }
        guard let data = GetClipboardData(UINT(CF_UNICODETEXT)), let source = GlobalLock(data) else { return nil }
        defer { GlobalUnlock(data) }
        return String(decodingCString: source.assumingMemoryBound(to: UInt16.self), as: UTF16.self)
    }
}
#endif
