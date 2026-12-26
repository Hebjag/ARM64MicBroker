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

#[cfg(windows)]
mod win {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr::{null, null_mut};
    use std::sync::OnceLock;
    use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM};
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::UI::Shell::{
        Shell_NotifyIconW, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NOTIFYICONDATAW,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
        DispatchMessageW, GetCursorPos, GetMessageW, LoadIconW, LoadImageW, MessageBoxW,
        PostQuitMessage, RegisterClassW, SetForegroundWindow, TrackPopupMenu, TranslateMessage,
        CW_USEDEFAULT, HICON, IDI_APPLICATION, IMAGE_ICON, LR_DEFAULTSIZE, LR_LOADFROMFILE,
        MB_ICONERROR, MB_OK, MF_GRAYED, MF_SEPARATOR, MF_STRING, MSG, TPM_BOTTOMALIGN,
        TPM_LEFTALIGN, TPM_RIGHTBUTTON, WM_APP, WM_COMMAND, WM_DESTROY, WM_RBUTTONUP,
        WNDCLASSW, WS_OVERLAPPEDWINDOW,
    };

    const WM_TRAYICON: u32 = WM_APP + 1;
    const IDM_STATUS: usize = 1001;
    const IDM_EXIT: usize = 1002;

    static ON_EXIT: OnceLock<std::sync::Mutex<Option<Box<dyn FnOnce() + Send>>>> = OnceLock::new();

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

    pub fn run_tray(on_exit: Box<dyn FnOnce() + Send>) {
        let _ = ON_EXIT.set(std::sync::Mutex::new(Some(on_exit)));

        unsafe {
            let hinstance = GetModuleHandleW(null());
            let class_name = to_wide_null("SwiftBrokerWinArmRustTrayClass");

            let wc = WNDCLASSW {
                style: 0,
                lpfnWndProc: Some(wnd_proc),
                cbClsExtra: 0,
                cbWndExtra: 0,
                hInstance: hinstance,
                hIcon: LoadIconW(null_mut(), IDI_APPLICATION),
                hCursor: null_mut(),
                hbrBackground: null_mut(),
                lpszMenuName: null(),
                lpszClassName: class_name.as_ptr(),
            };
            RegisterClassW(&wc);

            let hwnd = CreateWindowExW(
                0,
                class_name.as_ptr(),
                class_name.as_ptr(),
                WS_OVERLAPPEDWINDOW,
                CW_USEDEFAULT,
                CW_USEDEFAULT,
                0,
                0,
                null_mut(),
                null_mut(),
                hinstance,
                null(),
            );

            if hwnd.is_null() {
                fire_exit();
                return;
            }

            let icon = load_tray_icon();
            let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
            nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
            nid.hWnd = hwnd;
            nid.uID = 1;
            nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
            nid.uCallbackMessage = WM_TRAYICON;
            nid.hIcon = icon;
            let tip = to_wide_null("SwiftBrokerWinArmRust");
            let max_len = nid.szTip.len() - 1;
            for (i, &c) in tip.iter().take(max_len).enumerate() {
                nid.szTip[i] = c;
            }

            Shell_NotifyIconW(NIM_ADD, &nid);

            let mut msg: MSG = std::mem::zeroed();
            while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }

            Shell_NotifyIconW(NIM_DELETE, &nid);
            fire_exit();
        }
    }

    unsafe fn load_tray_icon() -> HICON {
        if let Ok(exe) = std::env::current_exe() {
            if let Some(dir) = exe.parent() {
                let ico_path = dir.join("app.ico");
                if ico_path.exists() {
                    let wide = to_wide_null(&ico_path.to_string_lossy());
                    let handle = LoadImageW(
                        null_mut(),
                        wide.as_ptr(),
                        IMAGE_ICON,
                        0,
                        0,
                        LR_LOADFROMFILE | LR_DEFAULTSIZE,
                    );
                    if !handle.is_null() {
                        return handle as HICON;
                    }
                }
            }
        }
        LoadIconW(null_mut(), IDI_APPLICATION)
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
        DestroyMenu(menu);
    }

    unsafe extern "system" fn wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        match msg {
            WM_TRAYICON => {
                if lparam as u32 == WM_RBUTTONUP {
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
