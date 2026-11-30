#if os(Windows)
import Foundation
import WinSDK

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
        let owner = WinSurface.main?.hwnd
        var cursor = POINT()
        GetCursorPos(&cursor)
        // Required so the menu closes when the user clicks elsewhere.
        if let owner { SetForegroundWindow(owner) }
        let flags = UINT(TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_RIGHTALIGN | TPM_TOPALIGN)
        // With TPM_RETURNCMD the BOOL result is really the chosen command ID.
        let result = TrackPopupMenu(menu, flags | UINT(TPM_NONOTIFY), cursor.x, cursor.y, 0, owner, nil)
        let chosen = Int(unsafeBitCast(result, to: Int32.self))
        guard chosen > 0, chosen <= items.count else { return }
        items[chosen - 1].action()
    }
}
#endif
