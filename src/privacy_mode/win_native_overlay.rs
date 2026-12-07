use super::win_topmost_window::{
    PRIVACY_WINDOW_CLASS, PRIVACY_WINDOW_NAME, WM_RUSTDESK_HIDE_WINDOWS, WM_RUSTDESK_SHOW_WINDOWS,
};
use hbb_common::{bail, log, ResultType};
use std::{
    ffi::CString,
    io::Error,
    mem::size_of,
    sync::mpsc,
    thread::{self, JoinHandle},
    time::Duration,
};
use winapi::{
    shared::{
        minwindef::{DWORD, FALSE, LPARAM, LRESULT, UINT, WPARAM},
        ntdef::NULL,
        windef::{HDC, HWND, POINT, RECT},
    },
    um::{
        libloaderapi::GetModuleHandleA,
        processthreadsapi::GetCurrentThreadId,
        wingdi::{GetStockObject, BLACK_BRUSH},
        winuser::{
            CreateWindowExA, DefWindowProcA, DestroyWindow, DispatchMessageA, FillRect,
            GetClientRect, GetMessageA, IsWindowVisible, KillTimer, PostMessageA,
            PostQuitMessage, PostThreadMessageA, RegisterClassExA, SetLayeredWindowAttributes,
            SetTimer, SetWindowPos, ShowWindow, TranslateMessage, CS_HREDRAW, CS_VREDRAW,
            HTTRANSPARENT, HWND_TOPMOST, LWA_ALPHA, MA_NOACTIVATE, MSG, SWP_NOACTIVATE,
            SWP_NOMOVE, SWP_NOSIZE, SWP_SHOWWINDOW, SW_HIDE, SW_SHOWNOACTIVATE, WM_APP, WM_CLOSE,
            WM_ERASEBKGND, WM_MOUSEACTIVATE, WM_NCHITTEST, WM_QUIT, WM_TIMER, WNDCLASSEXA,
            WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT,
            WS_POPUP,
        },
    },
};
use windows::Win32::{
    Foundation::HWND as WinHwnd,
    UI::WindowsAndMessaging::{SetWindowDisplayAffinity, WINDOW_DISPLAY_AFFINITY},
};

// Official Win10 2004+ (Build 19041) display affinity: window renders pitch-black
// on physical monitors while DWM excludes it from DXGI/WGC/GDI screen capture.
const WDA_EXCLUDEFROMCAPTURE: u32 = 0x0000_0011;
const WM_PRIVACY_QUIT: UINT = WM_APP + 5;
const TOPMOST_TIMER_ID: usize = 1;
const TOPMOST_TIMER_MS: UINT = 250;
const ERROR_CLASS_ALREADY_EXISTS: i32 = 1410;

pub(super) struct NativeOverlayHandle {
    thread_id: DWORD,
    hwnds: Vec<usize>,
    join: Option<JoinHandle<()>>,
}

impl Drop for NativeOverlayHandle {
    fn drop(&mut self) {
        self.stop();
    }
}

impl NativeOverlayHandle {
    pub(super) fn is_running(&self) -> bool {
        self.thread_id != 0
    }

    pub(super) fn start(monitor_rects: Vec<RECT>) -> ResultType<Self> {
        if monitor_rects.is_empty() {
            bail!("No monitors found for native privacy overlay");
        }

        let (tx, rx) = mpsc::channel::<ResultType<(DWORD, Vec<usize>)>>();
        let join = thread::Builder::new()
            .name("zeroframe-privacy-overlay".to_owned())
            .spawn(move || run_overlay_thread(monitor_rects, tx))?;

        match rx.recv_timeout(Duration::from_secs(3)) {
            Ok(Ok((thread_id, hwnds))) => Ok(Self {
                thread_id,
                hwnds,
                join: Some(join),
            }),
            Ok(Err(e)) => {
                let _ = join.join();
                Err(e)
            }
            Err(e) => {
                bail!("Timed out starting native privacy overlay thread: {}", e);
            }
        }
    }

    pub(super) fn stop(&mut self) {
        if self.thread_id != 0 {
            unsafe {
                let _ = PostThreadMessageA(self.thread_id, WM_PRIVACY_QUIT, 0, 0);
                for &raw in &self.hwnds {
                    if raw != 0 {
                        let _ = PostMessageA(raw as HWND, WM_CLOSE, 0, 0);
                    }
                }
            }
            self.thread_id = 0;
        }
        self.hwnds.clear();
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}

fn run_overlay_thread(
    monitor_rects: Vec<RECT>,
    ready_tx: mpsc::Sender<ResultType<(DWORD, Vec<usize>)>>,
) {
    let created = unsafe { create_overlay_windows(&monitor_rects) };
    let hwnds = match created {
        Ok(list) => list,
        Err(e) => {
            let _ = ready_tx.send(Err(e));
            return;
        }
    };

    let raw_hwnds: Vec<usize> = hwnds.iter().map(|&h| h as usize).collect();
    let tid = unsafe { GetCurrentThreadId() };
    if ready_tx.send(Ok((tid, raw_hwnds))).is_err() {
        unsafe { destroy_all(&hwnds) };
        return;
    }

    unsafe {
        let mut msg = MSG {
            hwnd: NULL as _,
            message: 0,
            wParam: 0,
            lParam: 0,
            time: 0,
            pt: POINT { x: 0, y: 0 },
        };
        while FALSE != GetMessageA(&mut msg, NULL as _, 0, 0) {
            if msg.message == WM_PRIVACY_QUIT || msg.message == WM_QUIT {
                break;
            }
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        destroy_all(&hwnds);
    }
}

unsafe fn create_overlay_windows(monitor_rects: &[RECT]) -> ResultType<Vec<HWND>> {
    let class_name = CString::new(PRIVACY_WINDOW_CLASS)?;
    let window_name = CString::new(PRIVACY_WINDOW_NAME)?;
    let hinstance = GetModuleHandleA(NULL as _);
    let black_brush = GetStockObject(BLACK_BRUSH as _);

    let wc = WNDCLASSEXA {
        cbSize: size_of::<WNDCLASSEXA>() as _,
        style: CS_HREDRAW | CS_VREDRAW,
        lpfnWndProc: Some(privacy_wnd_proc),
        cbClsExtra: 0,
        cbWndExtra: 0,
        hInstance: hinstance,
        hIcon: NULL as _,
        hCursor: NULL as _,
        hbrBackground: black_brush as _,
        lpszMenuName: NULL as _,
        lpszClassName: class_name.as_ptr(),
        hIconSm: NULL as _,
    };

    if RegisterClassExA(&wc) == 0 {
        let err = Error::last_os_error();
        if err.raw_os_error() != Some(ERROR_CLASS_ALREADY_EXISTS) {
            bail!("RegisterClassExA failed for privacy overlay: {}", err);
        }
    }

    let ex_style = WS_EX_TOPMOST
        | WS_EX_TOOLWINDOW
        | WS_EX_TRANSPARENT
        | WS_EX_LAYERED
        | WS_EX_NOACTIVATE;

    let mut hwnds = Vec::with_capacity(monitor_rects.len());
    for rc in monitor_rects {
        let width = rc.right - rc.left;
        let height = rc.bottom - rc.top;
        if width <= 0 || height <= 0 {
            continue;
        }
        let hwnd = CreateWindowExA(
            ex_style,
            class_name.as_ptr(),
            window_name.as_ptr(),
            WS_POPUP,
            rc.left,
            rc.top,
            width,
            height,
            NULL as _,
            NULL as _,
            hinstance,
            NULL as _,
        );
        if hwnd.is_null() {
            let err = Error::last_os_error();
            destroy_all(&hwnds);
            bail!("CreateWindowExA failed for privacy overlay: {}", err);
        }

        if FALSE == SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA) {
            let err = Error::last_os_error();
            let _ = DestroyWindow(hwnd);
            destroy_all(&hwnds);
            bail!(
                "SetLayeredWindowAttributes failed for privacy overlay: {}",
                err
            );
        }

        // Fail hard if capture exclusion is refused so we never black out the
        // remote controller's screen.
        if let Err(err) = SetWindowDisplayAffinity(
            WinHwnd(hwnd as _),
            WINDOW_DISPLAY_AFFINITY(WDA_EXCLUDEFROMCAPTURE),
        ) {
            let _ = DestroyWindow(hwnd);
            destroy_all(&hwnds);
            bail!(
                "SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE) failed: {}",
                err
            );
        }

        hwnds.push(hwnd);
    }

    if hwnds.is_empty() {
        bail!("No valid monitor geometry for native privacy overlay");
    }
    log::info!(
        "Native WDA_EXCLUDEFROMCAPTURE privacy overlay ready ({} monitor(s))",
        hwnds.len()
    );
    Ok(hwnds)
}

unsafe fn destroy_all(hwnds: &[HWND]) {
    for &hwnd in hwnds {
        if !hwnd.is_null() {
            let _ = KillTimer(hwnd, TOPMOST_TIMER_ID);
            let _ = DestroyWindow(hwnd);
        }
    }
}

unsafe extern "system" fn privacy_wnd_proc(
    hwnd: HWND,
    msg: UINT,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        m if m == WM_RUSTDESK_SHOW_WINDOWS => {
            ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            SetWindowPos(
                hwnd,
                HWND_TOPMOST,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW,
            );
            SetTimer(hwnd, TOPMOST_TIMER_ID, TOPMOST_TIMER_MS, None);
            0
        }
        m if m == WM_RUSTDESK_HIDE_WINDOWS => {
            KillTimer(hwnd, TOPMOST_TIMER_ID);
            ShowWindow(hwnd, SW_HIDE);
            0
        }
        WM_TIMER if wparam == TOPMOST_TIMER_ID => {
            if FALSE != IsWindowVisible(hwnd) {
                SetWindowPos(
                    hwnd,
                    HWND_TOPMOST,
                    0,
                    0,
                    0,
                    0,
                    SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
                );
            }
            0
        }
        WM_ERASEBKGND => {
            let mut rc = RECT {
                left: 0,
                top: 0,
                right: 0,
                bottom: 0,
            };
            if FALSE != GetClientRect(hwnd, &mut rc) {
                FillRect(wparam as HDC, &rc, GetStockObject(BLACK_BRUSH as _) as _);
            }
            1
        }
        WM_NCHITTEST => HTTRANSPARENT,
        WM_MOUSEACTIVATE => MA_NOACTIVATE as LRESULT,
        WM_CLOSE => {
            KillTimer(hwnd, TOPMOST_TIMER_ID);
            ShowWindow(hwnd, SW_HIDE);
            PostQuitMessage(0);
            0
        }
        _ => DefWindowProcA(hwnd, msg, wparam, lparam),
    }
}

#[cfg(test)]
mod tests {
    use super::WDA_EXCLUDEFROMCAPTURE;

    #[test]
    fn wda_exclude_from_capture_matches_win32_constant() {
        assert_eq!(WDA_EXCLUDEFROMCAPTURE, 0x0000_0011);
    }
}
