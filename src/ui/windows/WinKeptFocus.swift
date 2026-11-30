// src/ui/windows/WinKeptFocus.swift
//
// The control being typed into, so a render that takes its view out and puts
// it back can give it the focus again (Engine.renderBody), as macOS's and
// iOS's KeptFocus do. Taken out, a view's controls are hidden, and hiding the
// focused one moved the focus off it: a form whose notice came or went with
// the first character typed (a sheet's "A provider is required.") kept that
// character and lost the rest.

#if os(Windows)
import WinSDK

@MainActor struct KeptFocus {
    let hwnd: HWND
    let selection: (start: DWORD, end: DWORD)

    /// The focused control, if it's inside `container`.
    static func inside(_ container: NativeView?) -> KeptFocus? {
        guard let container, let root = WinView.existing(container), let focused = GetFocus(),
              let control = WinControl.byHwnd[focused], let view = control.view else { return nil }
        var ancestor: WinView? = view
        while let current = ancestor, current !== root { ancestor = current.parent }
        guard ancestor != nil else { return nil }
        // EM_GETSEL: a field's or editor's caret and selection; others answer 0, 0.
        var start: DWORD = 0, end: DWORD = 0
        withUnsafeMutablePointer(to: &start) { s in
            withUnsafeMutablePointer(to: &end) { e in
                _ = SendMessageW(focused, UINT(EM_GETSEL), WPARAM(UInt(bitPattern: s)), LPARAM(Int(bitPattern: e)))
            }
        }
        return KeptFocus(hwnd: focused, selection: (start, end))
    }

    func restore() {
        guard IsWindow(hwnd), GetFocus() != hwnd else { return }
        SetFocus(hwnd)
        SendMessageW(hwnd, UINT(EM_SETSEL), WPARAM(selection.start), LPARAM(selection.end))
    }
}
#endif
