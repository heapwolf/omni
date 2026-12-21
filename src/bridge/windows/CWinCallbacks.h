// Calls across 32-bit Windows' two calling conventions. Win32 calls a window
// procedure, and is called, with __stdcall (CALLBACK, WINAPI): the callee
// pops its arguments. Swift has only the C convention, __cdecl, where the
// caller does; a closure it makes for a WNDPROC is __cdecl even though the
// type says CALLBACK, and returns with the stack 16 bytes off, so the window
// crashes on its first message. On x64 and arm64 there is one convention and
// none of this is needed: Swift uses these only on i386.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// How many window procedures can be forwarded: one slot per call site.
#define OMNI_WIN_WNDPROC_SLOTS 8

/// A __stdcall window procedure that forwards to `proc`, a __cdecl one with
/// WNDPROC's arguments (a Swift closure). One per slot; a slot's procedure
/// replaces the one before it. NULL for a slot out of range.
void* omni_win_wndproc(int32_t slot, void* proc);

/// TaskDialogIndirect, looked up as `function`, called as __stdcall. The
/// config is a TASKDIALOGCONFIG; the result an HRESULT.
int32_t omni_win_call_task_dialog_indirect(void* function, const void* config, int32_t* button,
                                           int32_t* radio_button, int32_t* verification_checked);

/// TrackPopupMenu, looked up as `function`, called as __stdcall. With
/// TPM_RETURNCMD the result is the chosen command's ID, 0 for none.
int32_t omni_win_call_track_popup_menu(void* function, void* menu, uint32_t flags, int32_t x, int32_t y,
                                       int32_t reserved, void* hwnd, const void* rect);

#ifdef __cplusplus
}
#endif
