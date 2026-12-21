// src/ui/windows/WinSheet.swift
//
// A sheet on Windows is what Windows 11 calls a content dialog: a rounded
// panel centred over the window, which dims and takes no input while it's
// up. It's a window of its own (a popup the main window owns), so it is
// above the main window's text fields and web views too, which no drawing
// in the main window could be.
//
// Its height is the first detent's, as macOS's sheet is (PresentationOptions'
// sheetSize there): .large the window's, .medium half, a fitted one the
// content's own height at the sheet's width.

#if os(Windows)
import Foundation
import WinSDK
import CWindows

/// The shade behind a sheet: a window of its own, translucent black over the
/// owner's client area. Painted into the owner instead, it went under the
/// owner's native controls (text fields, drop-downs are child windows), which
/// showed through bright.
@MainActor
final class WinDim {
    let hwnd: HWND

    private static let className: [WCHAR] = {
        let name = Win32.wide("OmniSheetDim")
        var wc = WNDCLASSEXW()
        wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        let proc: WNDPROC = { hwnd, message, wParam, lParam in
            // Clicks on the shade are swallowed, and don't activate it: the
            // window behind stays enabled for its frame (resize, move), not its content.
            if message == UINT(WM_MOUSEACTIVATE) { return LRESULT(4) } // MA_NOACTIVATEANDEAT
            return DefWindowProcW(hwnd, message, wParam, lParam)
        }
        wc.lpfnWndProc = Win32.windowProcedure(proc, slot: 1)
        wc.hInstance = Win32.instance
        wc.hbrBackground = GetStockObject(BLACK_BRUSH)?.assumingMemoryBound(to: HBRUSH__.self)
        name.withUnsafeBufferPointer { buffer in
            wc.lpszClassName = buffer.baseAddress
            _ = RegisterClassExW(&wc)
        }
        return name
    }()

    init?(over owner: WinSurface) {
        // Layered for the alpha, never activated; it takes the clicks meant for
        // the content behind it.
        let ex = DWORD(WS_EX_LAYERED) | DWORD(WS_EX_NOACTIVATE) | DWORD(WS_EX_TOOLWINDOW)
        let popup = DWORD(0x8000_0000) // WS_POPUP
        guard let made = WinDim.className.withUnsafeBufferPointer({ name in
            CreateWindowExW(ex, name.baseAddress, nil, popup, 0, 0, 0, 0, owner.hwnd, nil, Win32.instance, nil)
        }) else { return nil }
        hwnd = made
        SetLayeredWindowAttributes(hwnd, 0, BYTE(77), DWORD(LWA_ALPHA)) // 0.3, as the painted shade was
    }

    /// Over the owner's client area, just under `sheet`.
    func cover(_ owner: WinSurface, below sheet: HWND) {
        var rect = RECT()
        GetClientRect(owner.hwnd, &rect)
        var origin = POINT(x: rect.left, y: rect.top)
        ClientToScreen(owner.hwnd, &origin)
        SetWindowPos(hwnd, nil, Int32(origin.x), Int32(origin.y), Int32(rect.right - rect.left), Int32(rect.bottom - rect.top),
                     UINT(SWP_NOACTIVATE | SWP_NOZORDER))
        ShowWindow(hwnd, SW_SHOWNOACTIVATE)
        // The sheet above the shade: both are owned by the window, so put the
        // sheet back on top of it.
        SetWindowPos(sheet, nil /* HWND_TOP */, 0, 0, 0, 0, UINT(SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE))
    }

    func destroy() { DestroyWindow(hwnd) }
}

@MainActor
final class WinSheet {
    let surface: WinSurface
    weak var owner: WinSurface?
    private let options: () -> PresentationOptions
    var onDismiss: (() -> Void)?
    private var isDismissed = false
    private var dim: WinDim?

    init(content: NativeView, options: @escaping () -> PresentationOptions, over owner: WinSurface?) {
        self.owner = owner
        self.options = options
        surface = WinSurface(title: "", width: 480, height: 320, owner: owner, popup: true)
        surface.setRoot(content)
        let opts = options()
        surface.backdrop = opts.background ?? Color(light: .white, dark: .rgba(r: 0.17, g: 0.17, b: 0.17, a: 1))
        // Windows 11's rounded corners and shadow for a popup.
        var corner: Int32 = 2 // DWMWCP_ROUND
        _ = DwmSetWindowAttribute(surface.hwnd, DWORD(33), &corner, DWORD(MemoryLayout<Int32>.size))
        var margins = MARGINS(cxLeftWidth: 1, cxRightWidth: 1, cyTopHeight: 1, cyBottomHeight: 1)
        _ = DwmExtendFrameIntoClientArea(surface.hwnd, &margins)
        surface.onEscape = { [weak self] in self?.dismissIfAllowed() }
        surface.onClose = { [weak self] in self?.dismissIfAllowed() }
    }

    func present() {
        guard let owner else { return }
        owner.sheets.append(self)
        dim = WinDim(over: owner)
        if dim == nil { owner.dimmed = true }
        resize()
        // Modal: the shade takes the clicks on the window behind, which stays
        // enabled so it can still be resized and moved. Without a shade, disabled.
        if dim == nil { EnableWindow(owner.hwnd, false) }
        ShowWindow(surface.hwnd, SW_SHOW)
        focus()
    }

    /// The keys to the sheet.
    func focus() {
        guard !isDismissed else { return }
        SetForegroundWindow(surface.hwnd)
        SetFocus(surface.hwnd)
    }

    func setContent(_ native: NativeView) {
        surface.setRoot(native)
        resize()
    }

    /// Sized and centred over its owner's client area.
    func resize() {
        guard let owner, !isDismissed else { return }
        let area = owner.size
        let opts = options()
        let margin = 32.0
        let maxWidth = max(200, area.width - margin * 2)
        let maxHeight = max(120, area.height - margin * 2)
        let natural = surface.root?.natural(width: nil) ?? .zero
        // Fit the content's width between 440 and 760. If .presentationMaxWidth is set, it replaces 760 (and the 440 minimum when smaller).
        let widest = opts.maxWidth ?? 760
        let width = min(maxWidth, max(min(440, widest), min(natural.width, widest)))
        let height: Double
        // No detent asked for: as tall as its content, up to the window's height
        // (macOS sizes a sheet to its content too). It scrolls past that.
        // (orderedDetents fills in .large when none were given: asked first.)
        switch (opts.detents == nil ? nil : opts.orderedDetents.first?.kind) ?? .fitted {
        case .large: height = maxHeight
        case .medium: height = maxHeight * 0.5
        case .fraction(let fraction): height = maxHeight * fraction
        case .height(let points): height = points
        case .fitted: height = surface.root.map { WinSheet.contentHeight($0, width: width) } ?? maxHeight
        }
        let h = min(max(height, 120), maxHeight)
        var origin = POINT(x: LONG(((area.width - width) / 2) * owner.scale), y: LONG(((area.height - h) / 2) * owner.scale))
        ClientToScreen(owner.hwnd, &origin)
        SetWindowPos(surface.hwnd, nil, Int32(origin.x), Int32(origin.y), Int32(width * owner.scale), Int32(h * owner.scale),
                     UINT(SWP_NOZORDER | SWP_NOACTIVATE))
        dim?.cover(owner, below: surface.hwnd)
        surface.setNeedsLayout()
    }

    /// How tall a view's content is at a width, looking into a vertical scroll
    /// view (which, flexible, asks for no height itself): a sheet whose root
    /// scrolls is fitted to what it scrolls.
    static func contentHeight(_ view: WinView, width: Double) -> Double {
        if let fixed = view.fixedHeight { return fixed }
        let ph = view.padding.leading + view.padding.trailing, pv = view.padding.top + view.padding.bottom
        let inner = max(0, width - ph)
        switch view.layout {
        case .scroll(.vertical):
            return (view.sizingChildren.map { $0.natural(width: inner).height }.max() ?? 0) + pv
        case .bin, .overlay:
            return (view.sizingChildren.map { contentHeight($0, width: inner) }.max() ?? 0) + pv
        default:
            return view.natural(width: width).height
        }
    }

    private func dismissIfAllowed() {
        if options().interactiveDismissDisabled == true { return }
        onDismiss?()
    }

    func dismiss() {
        guard !isDismissed else { return }
        isDismissed = true
        if let owner {
            owner.sheets.removeAll { $0 === self }
            owner.dimmed = owner.sheets.contains { $0.dim == nil }
            // Before the sheet goes, or Windows activates another app's window.
            if owner.sheets.isEmpty { EnableWindow(owner.hwnd, true) } // harmless if it never was disabled
            SetForegroundWindow(owner.hwnd)
        }
        dim?.destroy()
        dim = nil
        surface.setRoot(nil)
        surface.destroy()
    }
}

// MARK: - Alerts

/// An alert as Windows' task dialog: the title as the main instruction, the
/// message under it, a button per action. The cancel action is also Escape
/// and the close box.
@MainActor
enum WinAlert {
    typealias TaskDialogIndirect = @convention(c) (UnsafePointer<TASKDIALOGCONFIG>?, UnsafeMutablePointer<Int32>?,
                                                   UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<WindowsBool>?) -> HRESULT

    /// Common Controls 6's, looked up once the app's activation context asks
    /// for that version (Win32.setUp). Imported directly, the .exe would bind
    /// to System32's version 5, which has no task dialog, and not start at all.
    static let taskDialogIndirect: TaskDialogIndirect? = {
        guard let module = LoadLibraryW(Win32.wide("comctl32.dll")),
              let symbol = GetProcAddress(module, "TaskDialogIndirect") else { return nil }
        return unsafeBitCast(symbol, to: TaskDialogIndirect.self)
    }()

    /// Calls it, nil if there's none: on 32-bit x86 through CWinCallbacks, as
    /// it's __stdcall there and a Swift function pointer is __cdecl.
    static func callTaskDialog(_ config: UnsafePointer<TASKDIALOGCONFIG>, _ pressed: UnsafeMutablePointer<Int32>) -> HRESULT? {
        guard let taskDialogIndirect else { return nil }
        #if arch(i386)
        return HRESULT(omni_win_call_task_dialog_indirect(unsafeBitCast(taskDialogIndirect, to: UnsafeMutableRawPointer.self),
                                                          config, pressed, nil, nil))
        #else
        return taskDialogIndirect(config, pressed, nil, nil)
        #endif
    }

    /// The index of the action chosen, or nil if it was cancelled with none.
    static func run(title: String, message: String?, actions: [AlertAction], owner: WinSurface?) -> Int? {
        var strings: [UnsafeMutablePointer<WCHAR>] = []
        defer { strings.forEach { $0.deallocate() } }
        func wide(_ text: String) -> UnsafeMutablePointer<WCHAR> {
            let units = Win32.wide(text)
            let pointer = UnsafeMutablePointer<WCHAR>.allocate(capacity: units.count)
            pointer.initialize(from: units, count: units.count)
            strings.append(pointer)
            return pointer
        }

        // Ids from 100, so none is taken for IDCANCEL (2).
        var buttons = actions.enumerated().map { index, action in
            TASKDIALOG_BUTTON(nButtonID: Int32(100 + index), pszButtonText: UnsafePointer(wide(action.title)))
        }
        let cancelIndex = actions.firstIndex { $0.role == .cancel }

        var config = TASKDIALOGCONFIG()
        config.cbSize = UINT(MemoryLayout<TASKDIALOGCONFIG>.size)
        config.hwndParent = owner?.hwnd
        config.hInstance = Win32.instance
        config.dwFlags = TASKDIALOG_FLAGS(TDF_POSITION_RELATIVE_TO_WINDOW.rawValue
                                          | (cancelIndex != nil ? TDF_ALLOW_DIALOG_CANCELLATION.rawValue : 0))
        config.pszWindowTitle = UnsafePointer(wide(Engine.appName ?? ""))
        config.pszMainInstruction = UnsafePointer(wide(title))
        if let message { config.pszContent = UnsafePointer(wide(message)) }
        var pressed: Int32 = 0
        let result = buttons.withUnsafeMutableBufferPointer { buffer -> HRESULT in
            config.cButtons = UINT(buffer.count)
            config.pButtons = UnsafePointer(buffer.baseAddress)
            config.nDefaultButton = Int32(100 + (actions.firstIndex { $0.role != .cancel } ?? 0))
            return WinAlert.callTaskDialog(&config, &pressed) ?? -1
        }
        // No task dialog (Common Controls 5): the cancel action, as if dismissed.
        guard result >= 0 else { return cancelIndex }
        if pressed == 2 { return cancelIndex } // IDCANCEL: Escape or the close box
        let index = Int(pressed) - 100
        return actions.indices.contains(index) ? index : cancelIndex
    }
}
#endif
