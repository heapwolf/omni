// See CWinCallbacks.h: __stdcall shims for 32-bit Windows.
#include "CWinCallbacks.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

namespace {

typedef LRESULT(__cdecl* CdeclWindowProcedure)(HWND, UINT, WPARAM, LPARAM);

CdeclWindowProcedure procedures[OMNI_WIN_WNDPROC_SLOTS] = {};

template <int Slot>
LRESULT CALLBACK forward(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
    CdeclWindowProcedure procedure = procedures[Slot];
    return procedure ? procedure(hwnd, message, wParam, lParam) : DefWindowProcW(hwnd, message, wParam, lParam);
}

const WNDPROC forwarders[OMNI_WIN_WNDPROC_SLOTS] = {
    forward<0>, forward<1>, forward<2>, forward<3>, forward<4>, forward<5>, forward<6>, forward<7>,
};

}  // namespace

extern "C" void* omni_win_wndproc(int32_t slot, void* proc) {
    if (slot < 0 || slot >= OMNI_WIN_WNDPROC_SLOTS) return nullptr;
    procedures[slot] = reinterpret_cast<CdeclWindowProcedure>(proc);
    return reinterpret_cast<void*>(forwarders[slot]);
}

extern "C" int32_t omni_win_call_task_dialog_indirect(void* function, const void* config, int32_t* button,
                                                      int32_t* radio_button, int32_t* verification_checked) {
    // TASKDIALOGCONFIG and BOOL by their size only: no commctrl.h, whose task
    // dialog needs Common Controls 6 declared.
    typedef HRESULT(WINAPI * TaskDialogIndirect)(const void*, int*, int*, BOOL*);
    return reinterpret_cast<TaskDialogIndirect>(function)(config, reinterpret_cast<int*>(button),
                                                          reinterpret_cast<int*>(radio_button),
                                                          reinterpret_cast<BOOL*>(verification_checked));
}

extern "C" int32_t omni_win_call_track_popup_menu(void* function, void* menu, uint32_t flags, int32_t x, int32_t y,
                                                  int32_t reserved, void* hwnd, const void* rect) {
    typedef BOOL(WINAPI * TrackPopupMenu)(HMENU, UINT, int, int, int, HWND, const RECT*);
    return reinterpret_cast<TrackPopupMenu>(function)(static_cast<HMENU>(menu), flags, x, y, reserved,
                                                      static_cast<HWND>(hwnd), static_cast<const RECT*>(rect));
}
