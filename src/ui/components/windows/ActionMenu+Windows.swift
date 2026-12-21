#if os(Windows)
import Foundation
import WinSDK
import CWindows

/// ActionMenu on Windows: a native popup menu at the cursor (TrackPopupMenu),
/// so a row's actions float above the table instead of unfolding inside a
/// fixed-height cell.
struct ActionMenuWindows: View {
    let items: [ActionItem]
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage).frame(width: 20, height: 20)
            .onTapGesture { showPopup() }
    }

    private func showPopup() {
        guard !items.isEmpty, let menu = CreatePopupMenu() else { return }
        defer { DestroyMenu(menu) }
        for (index, item) in items.enumerated() {
            // Command IDs start at 1: TrackPopupMenu returns 0 for "dismissed".
            AppendMenuW(menu, UINT(MF_STRING), UINT_PTR(index + 1), Win32.wide(item.title))
        }
        // The window it was clicked in (a sheet's, perhaps), else the main one.
        let owner = GetActiveWindow() ?? WinSurface.main?.hwnd
        var cursor = POINT()
        GetCursorPos(&cursor)
        // Required so the menu closes when the user clicks elsewhere.
        if let owner { SetForegroundWindow(owner) }
        let flags = UINT(TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON | TPM_RIGHTALIGN | TPM_TOPALIGN)
        guard let track = ActionMenuWindows.trackPopupMenu else { return }
        // On 32-bit x86 it's __stdcall, and a Swift function pointer is __cdecl.
        #if arch(i386)
        let chosen = Int(omni_win_call_track_popup_menu(unsafeBitCast(track, to: UnsafeMutableRawPointer.self), menu, flags,
                                                        Int32(cursor.x), Int32(cursor.y), 0, owner, nil))
        #else
        let chosen = Int(track(menu, flags, Int32(cursor.x), Int32(cursor.y), 0, owner, nil))
        #endif
        guard chosen > 0, chosen <= items.count else { return }
        items[chosen - 1].action()
    }

    /// TrackPopupMenu, typed by hand. With TPM_RETURNCMD its BOOL result is the
    /// chosen command's ID, but how WinSDK imports BOOL differs between
    /// toolchains: WindowsBool on one, Bool on another, where a cast to the ID
    /// trapped (sizes differ) on every "⋯". Looked up with an Int32 result, it
    /// is the ID everywhere, as WinAlert does for TaskDialogIndirect.
    typealias TrackPopupMenuFunction = @convention(c) (HMENU?, UINT, Int32, Int32, Int32, HWND?,
                                                       UnsafePointer<RECT>?) -> Int32
    static let trackPopupMenu: TrackPopupMenuFunction? = {
        guard let user32 = GetModuleHandleW(Win32.wide("user32.dll")),
              let symbol = GetProcAddress(user32, "TrackPopupMenu") else { return nil }
        return unsafeBitCast(symbol, to: TrackPopupMenuFunction.self)
    }()
}
#endif
