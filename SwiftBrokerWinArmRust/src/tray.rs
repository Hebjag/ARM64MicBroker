#[cfg(windows)]
pub use win::run_tray;
#[cfg(windows)]
pub use win::show_error_dialog;

#[cfg(not(windows))]
pub fn run_tray(on_exit: Box<dyn FnOnce() + Send>) {
    eprintln!("Running headless (Ctrl+C to exit)...");
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("ctrl_c runtime");
    rt.block_on(async {
        let _ = tokio::signal::ctrl_c().await;
    });
    on_exit();
}

#[cfg(not(windows))]
pub fn show_error_dialog(message: &str) {
    eprintln!("ERROR: {message}");
}

/// Parses an `.ico` file and returns the raw bytes of the icon image entry
/// whose size is closest to `desired_px`.
#[cfg(any(windows, test))]
pub(crate) fn select_ico_entry(ico_bytes: &[u8], desired_px: u32) -> Option<&[u8]> {
    if ico_bytes.len() < 6 {
        return None;
    }
    let reserved = u16::from_le_bytes([ico_bytes[0], ico_bytes[1]]);
    let ico_type = u16::from_le_bytes([ico_bytes[2], ico_bytes[3]]);
    let count = u16::from_le_bytes([ico_bytes[4], ico_bytes[5]]) as usize;
    if reserved != 0 || ico_type != 1 || count == 0 {
        return None;
    }

    let mut best: Option<(u32, &[u8])> = None;
    for i in 0..count {
        let base = 6 + i * 16;
        if base + 16 > ico_bytes.len() {
            break;
        }
        let width_raw = ico_bytes[base] as u32;
        let width = if width_raw == 0 { 256 } else { width_raw };
        let size = u32::from_le_bytes([
            ico_bytes[base + 8],
            ico_bytes[base + 9],
            ico_bytes[base + 10],
            ico_bytes[base + 11],
        ]) as usize;
        let offset = u32::from_le_bytes([
            ico_bytes[base + 12],
            ico_bytes[base + 13],
            ico_bytes[base + 14],
            ico_bytes[base + 15],
        ]) as usize;
        if size == 0 || offset.saturating_add(size) > ico_bytes.len() {
            continue;
        }
        // Prefer exact match, then smallest icon >= desired_px, then largest icon < desired_px.
        let score = if width == desired_px {
            0
        } else if width > desired_px {
            width - desired_px
        } else {
            1000 + (desired_px - width)
        };
        let slice = &ico_bytes[offset..offset + size];
        match best {
            None => best = Some((score, slice)),
            Some((best_score, _)) if score < best_score => best = Some((score, slice)),
            _ => {}
        }
    }
    best.map(|(_, slice)| slice)
}

#[cfg(windows)]
mod win {
    use super::select_ico_entry;
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr::{null, null_mut};
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::OnceLock;
    use std::time::Duration;
    use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM};
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::UI::Shell::{
        Shell_NotifyIconW, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NOTIFYICONDATAW,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, CreateIconFromResourceEx, CreatePopupMenu, CreateWindowExW, DefWindowProcW,
        DestroyIcon, DestroyMenu, DestroyWindow, DispatchMessageW, GetCursorPos, GetMessageW,
        GetSystemMetrics, LoadIconW, LoadImageW, MessageBoxW, PostMessageW, PostQuitMessage,
        RegisterClassW, RegisterWindowMessageW, SetForegroundWindow, TrackPopupMenu,
        TranslateMessage, HICON, IDI_APPLICATION, IMAGE_ICON, LR_DEFAULTCOLOR, LR_DEFAULTSIZE,
        LR_LOADFROMFILE, MB_ICONERROR, MB_OK, MF_GRAYED, MF_SEPARATOR, MF_STRING, MSG, SM_CXSMICON,
        SM_CYSMICON, TPM_BOTTOMALIGN, TPM_LEFTALIGN, TPM_RIGHTBUTTON, WM_APP, WM_COMMAND,
        WM_CONTEXTMENU, WM_DESTROY, WM_LBUTTONUP, WM_NULL, WM_RBUTTONUP, WNDCLASSW, WS_POPUP,
    };

    const EMBEDDED_ICO: &[u8] = include_bytes!("../app.ico");
    const WM_TRAYICON: u32 = WM_APP + 1;
    const TRAY_ICON_ID: u32 = 1;
    const IDM_STATUS: usize = 1001;
    const IDM_EXIT: usize = 1002;

    static ON_EXIT: OnceLock<std::sync::Mutex<Option<Box<dyn FnOnce() + Send>>>> = OnceLock::new();
    static WM_TASKBAR_CREATED: AtomicU32 = AtomicU32::new(0);
    static TRAY_ICON: OnceLock<std::sync::Mutex<Option<(isize, bool)>>> = OnceLock::new();

    fn to_wide_null(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(Some(0)).collect()
    }

    pub fn show_error_dialog(message: &str) {
        let title = to_wide_null("SwiftBrokerWinArmRust");
        let text = to_wide_null(message);
        unsafe {
            MessageBoxW(null_mut(), text.as_ptr(), title.as_ptr(), MB_OK | MB_ICONERROR);
        }
    }

    unsafe fn build_nid(hwnd: HWND, hicon: HICON) -> NOTIFYICONDATAW {
        let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
        nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
        nid.hWnd = hwnd;
        nid.uID = TRAY_ICON_ID;
        nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        nid.uCallbackMessage = WM_TRAYICON;
        nid.hIcon = hicon;
        let tip = to_wide_null("SwiftBrokerWinArmRust (127.0.0.1:5000)");
        let max_len = nid.szTip.len() - 1;
        for (i, &c) in tip.iter().take(max_len).enumerate() {
            nid.szTip[i] = c;
        }
        nid
    }

    unsafe fn add_tray_icon_with_retry(hwnd: HWND, hicon: HICON) -> bool {
        let nid = build_nid(hwnd, hicon);
        for attempt in 0..10 {
            if Shell_NotifyIconW(NIM_ADD, &nid) != 0 {
                return true;
            }
            if attempt < 9 {
                std::thread::sleep(Duration::from_millis(250));
            }
        }
        false
    }

    pub fn run_tray(on_exit: Box<dyn FnOnce() + Send>) {
        let _ = ON_EXIT.set(std::sync::Mutex::new(Some(on_exit)));

        unsafe {
            let taskbar_msg = RegisterWindowMessageW(to_wide_null("TaskbarCreated").as_ptr());
            WM_TASKBAR_CREATED.store(taskbar_msg, Ordering::Relaxed);

            let hinstance = GetModuleHandleW(null());
            let class_name = to_wide_null("SwiftBrokerWinArmRustTrayClass");
            let (icon, owns_icon) = load_tray_icon();
            let _ = TRAY_ICON.set(std::sync::Mutex::new(Some((icon as isize, owns_icon))));

            let wc = WNDCLASSW {
                style: 0,
                lpfnWndProc: Some(wnd_proc),
                cbClsExtra: 0,
                cbWndExtra: 0,
                hInstance: hinstance,
                hIcon: icon,
                hCursor: null_mut(),
                hbrBackground: null_mut(),
                lpszMenuName: null(),
                lpszClassName: class_name.as_ptr(),
            };
            RegisterClassW(&wc);

            // Hidden top-level WS_POPUP window receives both tray callbacks and TaskbarCreated
            // broadcasts (unlike HWND_MESSAGE windows, which do not receive broadcasts).
            let hwnd = CreateWindowExW(
                0,
                class_name.as_ptr(),
                class_name.as_ptr(),
                WS_POPUP,
                0,
                0,
                0,
                0,
                null_mut(),
                null_mut(),
                hinstance,
                null(),
            );

            if hwnd.is_null() {
                if owns_icon {
                    DestroyIcon(icon);
                }
                fire_exit();
                return;
            }

            if !add_tray_icon_with_retry(hwnd, icon) {
                show_error_dialog(
                    "SwiftBrokerWinArmRust is running on http://127.0.0.1:5000, but Windows could not add the system tray icon.",
                );
            }

            let mut msg: MSG = std::mem::zeroed();
            while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }

            let nid = build_nid(hwnd, icon);
            Shell_NotifyIconW(NIM_DELETE, &nid);
            if owns_icon {
                DestroyIcon(icon);
            }
            fire_exit();
        }
    }

    unsafe fn load_tray_icon() -> (HICON, bool) {
        let cx = GetSystemMetrics(SM_CXSMICON).max(16);
        let cy = GetSystemMetrics(SM_CYSMICON).max(16);

        // 1. Prefer the embedded app.ico so standalone .exe builds always have the real icon.
        if let Some(entry) = select_ico_entry(EMBEDDED_ICO, cx as u32) {
            let handle = CreateIconFromResourceEx(
                entry.as_ptr(),
                entry.len() as u32,
                1,
                0x0003_0000,
                cx,
                cy,
                LR_DEFAULTCOLOR,
            );
            if !handle.is_null() {
                return (handle, true);
            }
        }

        // 2. Fall back to app.ico next to the executable.
        if let Ok(exe) = std::env::current_exe() {
            if let Some(dir) = exe.parent() {
                let ico_path = dir.join("app.ico");
                if ico_path.exists() {
                    let wide = to_wide_null(&ico_path.to_string_lossy());
                    let handle = LoadImageW(
                        null_mut(),
                        wide.as_ptr(),
                        IMAGE_ICON,
                        cx,
                        cy,
                        LR_LOADFROMFILE | LR_DEFAULTSIZE,
                    );
                    if !handle.is_null() {
                        return (handle as HICON, true);
                    }
                }
            }
        }

        // 3. Final fallback to the default Windows application icon.
        (LoadIconW(null_mut(), IDI_APPLICATION), false)
    }

    unsafe fn show_context_menu(hwnd: HWND) {
        let menu = CreatePopupMenu();
        if menu.is_null() {
            return;
        }
        let status_label = to_wide_null("SwiftBrokerWinArmRust (127.0.0.1:5000)");
        let exit_label = to_wide_null("Exit");
        AppendMenuW(menu, MF_STRING | MF_GRAYED, IDM_STATUS, status_label.as_ptr());
        AppendMenuW(menu, MF_SEPARATOR, 0, null());
        AppendMenuW(menu, MF_STRING, IDM_EXIT, exit_label.as_ptr());

        let mut pt = POINT { x: 0, y: 0 };
        GetCursorPos(&mut pt);
        SetForegroundWindow(hwnd);
        TrackPopupMenu(
            menu,
            TPM_LEFTALIGN | TPM_BOTTOMALIGN | TPM_RIGHTBUTTON,
            pt.x,
            pt.y,
            0,
            hwnd,
            null(),
        );
        PostMessageW(hwnd, WM_NULL, 0, 0);
        DestroyMenu(menu);
    }

    unsafe extern "system" fn wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        let taskbar_msg = WM_TASKBAR_CREATED.load(Ordering::Relaxed);
        if taskbar_msg != 0 && msg == taskbar_msg {
            if let Some(mutex) = TRAY_ICON.get() {
                if let Ok(guard) = mutex.lock() {
                    if let Some((icon_raw, _)) = *guard {
                        let _ = add_tray_icon_with_retry(hwnd, icon_raw as HICON);
                    }
                }
            }
            return 0;
        }

        match msg {
            WM_TRAYICON => {
                let event = (lparam as usize & 0xFFFF) as u32;
                if matches!(event, WM_RBUTTONUP | WM_LBUTTONUP | WM_CONTEXTMENU) {
                    show_context_menu(hwnd);
                }
                0
            }
            WM_COMMAND => {
                let cmd_id = wparam & 0xFFFF;
                if cmd_id == IDM_EXIT {
                    DestroyWindow(hwnd);
                }
                0
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }

    fn fire_exit() {
        if let Some(mutex) = ON_EXIT.get() {
            if let Ok(mut guard) = mutex.lock() {
                if let Some(cb) = guard.take() {
                    cb();
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_ico_selects_expected_sizes() {
        let ico = include_bytes!("../app.ico");
        let e16 = select_ico_entry(ico, 16).expect("16px DIB32 icon entry");
        assert_eq!(e16.len(), 1128);
        assert_eq!(&e16[..4], &40u32.to_le_bytes()); // BITMAPINFOHEADER

        let e24 = select_ico_entry(ico, 24).expect("24px DIB32 icon entry");
        assert_eq!(e24.len(), 2440);
        assert_eq!(&e24[..4], &40u32.to_le_bytes());

        let e32 = select_ico_entry(ico, 32).expect("32px DIB32 icon entry");
        assert_eq!(e32.len(), 4264);
        assert_eq!(&e32[..4], &40u32.to_le_bytes());

        let e256 = select_ico_entry(ico, 256).expect("256px PNG icon entry");
        assert_eq!(&e256[..8], &[137, 80, 78, 71, 13, 10, 26, 10]);
    }
}
