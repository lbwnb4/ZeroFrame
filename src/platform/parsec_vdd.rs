use hbb_common::{bail, lazy_static, log, ResultType};
use std::{
    collections::HashSet,
    mem::{size_of, zeroed},
    ptr::null_mut,
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
        mpsc, Arc, Mutex,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use winapi::{
    shared::{
        guiddef::GUID,
        minwindef::{DWORD, FALSE, TRUE},
        ntdef::{HANDLE, NULL, WCHAR},
        winerror::ERROR_IO_PENDING,
    },
    um::{
        errhandlingapi::GetLastError,
        fileapi::{CreateFileW, OPEN_EXISTING},
        handleapi::{CloseHandle, INVALID_HANDLE_VALUE},
        ioapiset::{DeviceIoControl, GetOverlappedResult},
        minwinbase::OVERLAPPED,
        setupapi::{
            SetupDiDestroyDeviceInfoList, SetupDiEnumDeviceInfo, SetupDiEnumDeviceInterfaces,
            SetupDiGetClassDevsW, SetupDiGetDeviceInterfaceDetailW, DIGCF_DEVICEINTERFACE,
            DIGCF_PRESENT, SP_DEVICE_INTERFACE_DATA, SP_DEVICE_INTERFACE_DETAIL_DATA_W,
            SP_DEVINFO_DATA,
        },
        synchapi::{CreateEventW, WaitForSingleObject},
        winbase::{
            SetThreadExecutionState, FILE_FLAG_NO_BUFFERING, FILE_FLAG_OVERLAPPED,
            FILE_FLAG_WRITE_THROUGH, WAIT_OBJECT_0,
        },
        wingdi::{
            DEVMODEW, DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_WIRED,
            DISPLAYCONFIG_OUTPUT_TECHNOLOGY_OTHER, DISPLAYCONFIG_PATH_INFO, DISPLAY_DEVICEW,
            DISPLAY_DEVICE_ACTIVE, DISPLAY_DEVICE_MIRRORING_DRIVER, DISPLAY_DEVICE_PRIMARY_DEVICE,
            DM_DISPLAYFREQUENCY, DM_PELSHEIGHT, DM_PELSWIDTH, DM_POSITION, QDC_ALL_PATHS,
            QDC_ONLY_ACTIVE_PATHS, SDC_ALLOW_CHANGES, SDC_APPLY, SDC_TOPOLOGY_EXTEND,
            SDC_TOPOLOGY_EXTERNAL, SDC_TOPOLOGY_INTERNAL, SDC_USE_DATABASE_CURRENT,
            SDC_USE_SUPPLIED_DISPLAY_CONFIG,
        },
        winnt::{
            ES_DISPLAY_REQUIRED, ES_SYSTEM_REQUIRED, FILE_ATTRIBUTE_NORMAL, FILE_SHARE_READ,
            FILE_SHARE_WRITE, GENERIC_READ, GENERIC_WRITE, LONG,
        },
        winuser::{
            ChangeDisplaySettingsExW, EnumDisplayDevicesW, EnumDisplaySettingsExW,
            SendMessageTimeoutW, SystemParametersInfoW, CDS_NORESET, CDS_SET_PRIMARY,
            CDS_UPDATEREGISTRY, DISP_CHANGE_SUCCESSFUL, ENUM_CURRENT_SETTINGS,
            ENUM_REGISTRY_SETTINGS, HWND_BROADCAST, SC_MONITORPOWER, SMTO_ABORTIFHUNG,
            SPIF_SENDCHANGE, SPI_GETDESKWALLPAPER, SPI_SETDESKWALLPAPER, WM_SYSCOMMAND,
        },
    },
};
use winreg::{enums::HKEY_LOCAL_MACHINE, RegKey};

const VDD_ADAPTER_GUID: GUID = GUID {
    Data1: 0x00b41627,
    Data2: 0x04c4,
    Data3: 0x429e,
    Data4: [0xa2, 0x6e, 0x02, 0x65, 0xcf, 0x50, 0xc8, 0xfa],
};
const VDD_ADAPTER_NAME: &str = "Parsec Virtual Display Adapter";
const VDD_IOCTL_ADD: DWORD = 0x0022_e004;
const VDD_IOCTL_REMOVE: DWORD = 0x0022_a008;
const VDD_IOCTL_UPDATE: DWORD = 0x0022_a00c;
const VDD_HEARTBEAT_INTERVAL: Duration = Duration::from_millis(100);
const VDD_ENUM_TIMEOUT: Duration = Duration::from_secs(3);
const VDD_FAILURE_COOLDOWN: Duration = Duration::from_secs(5);
const VDD_RECONNECT_RELEASE_GRACE: Duration = Duration::from_secs(5);
const VDD_ORPHAN_RECOVERY_COOLDOWN: Duration = Duration::from_secs(20);
const VDD_IOCTL_TIMEOUT_MS: DWORD = 1500;
pub const MAX_EXTRA_VIRTUAL_DISPLAYS: usize = 4;

#[link(name = "cfgmgr32")]
extern "system" {
    fn CM_Disable_DevNode(dnDevInst: DWORD, ulFlags: DWORD) -> DWORD;
    fn CM_Enable_DevNode(dnDevInst: DWORD, ulFlags: DWORD) -> DWORD;
}

#[link(name = "user32")]
extern "system" {
    fn GetDisplayConfigBufferSizes(
        flags: DWORD,
        num_path_array_elements: *mut DWORD,
        num_mode_info_array_elements: *mut DWORD,
    ) -> LONG;
    fn QueryDisplayConfig(
        flags: DWORD,
        num_path_array_elements: *mut DWORD,
        path_array: *mut DISPLAYCONFIG_PATH_INFO,
        num_mode_info_array_elements: *mut DWORD,
        mode_info_array: *mut DISPLAYCONFIG_MODE_INFO,
        current_topology_id: *mut DWORD,
    ) -> LONG;
    fn SetDisplayConfig(
        num_path_array_elements: DWORD,
        path_array: *const DISPLAYCONFIG_PATH_INFO,
        num_mode_info_array_elements: DWORD,
        mode_info_array: *const DISPLAYCONFIG_MODE_INFO,
        flags: DWORD,
    ) -> LONG;
}

struct SavedDisplayConfig {
    paths: Vec<DISPLAYCONFIG_PATH_INFO>,
    modes: Vec<DISPLAYCONFIG_MODE_INFO>,
}

struct SavedDisplay {
    name: [WCHAR; 32],
    dm: DEVMODEW,
    primary: bool,
}

type PhysicalTargetId = (i32, u32, u32);

pub struct ParsecVddSession {
    stop: Arc<AtomicBool>,
    heartbeat: Option<JoinHandle<()>>,
    saved_config: Option<SavedDisplayConfig>,
    saved_physical: Vec<SavedDisplay>,
    initial_physical_targets: HashSet<PhysicalTargetId>,
    switched_topology: bool,
    activated_at: Instant,
    physical_was_detached: bool,
    physical_wake_hits: u8,
}

lazy_static::lazy_static! {
    static ref GLOBAL_VDD_LIFECYCLE_LOCK: Mutex<()> = Mutex::new(());
    static ref GLOBAL_VDD_SESSION: Mutex<Option<ParsecVddSession>> = Mutex::new(None);
    static ref LAST_VDD_FAILURE: Mutex<Option<Instant>> = Mutex::new(None);
    static ref LAST_ORPHAN_RECOVERY: Mutex<Option<Instant>> = Mutex::new(None);
    static ref LAST_LOCAL_USER_ACTIVITY: Mutex<Option<Instant>> = Mutex::new(None);
    static ref EXTRA_VDD_TX: Mutex<Option<mpsc::Sender<ExtraVddCmd>>> = Mutex::new(None);
}

static GLOBAL_VDD_ACTIVE: AtomicBool = AtomicBool::new(false);
static GLOBAL_VDD_RELEASE_GEN: AtomicU64 = AtomicU64::new(0);
static EXTRA_VDD_COUNT: AtomicUsize = AtomicUsize::new(0);

enum ExtraVddCmd {
    Add {
        width: u32,
        height: u32,
        hz: u32,
        reply: mpsc::Sender<ResultType<usize>>,
    },
    RemoveOne {
        reply: mpsc::Sender<ResultType<usize>>,
    },
    RemoveAll {
        reply: mpsc::Sender<ResultType<usize>>,
    },
}

fn validate_extra_add_count(current: usize) -> ResultType<()> {
    if current >= MAX_EXTRA_VIRTUAL_DISPLAYS {
        bail!(
            "Up to {} virtual displays can be added at the same time",
            MAX_EXTRA_VIRTUAL_DISPLAYS
        );
    }
    Ok(())
}

pub fn extra_display_count() -> usize {
    EXTRA_VDD_COUNT.load(Ordering::Relaxed)
}

pub const EXTRA_DISPLAY_CUSTOM_FLAG: u32 = 0x4000_0000;

/// Decode `ToggleVirtualDisplay.display` into `(width, height, hz)`.
/// Legacy clients send `0` (or small display indices), which keeps `1920x1080 @ 60Hz`.
/// Wireless Secondary Display clients set bit 30 (`0x4000_0000`) and pack:
/// - bits 21..29: `width / 8` (9 bits, up to 4088 px)
/// - bits 12..20: `height / 8` (9 bits, up to 4088 px)
/// - bits 4..11:  `hz` (8 bits, clamped to 60..=240)
pub fn decode_extra_display_request(encoded: i32) -> (u32, u32, u32) {
    let raw = encoded as u32;
    if (raw & EXTRA_DISPLAY_CUSTOM_FLAG) == 0 {
        return (1920, 1080, 60);
    }
    let w = (((raw >> 21) & 0x1FF) * 8).clamp(640, 3840);
    let h = (((raw >> 12) & 0x1FF) * 8).clamp(480, 3840);
    let hz = ((raw >> 4) & 0xFF).clamp(60, 240);
    (w, h, hz)
}

pub fn should_activate_screen_off_vdd(
    extra_vdd_count: usize,
    is_vdd_display: bool,
    gdi_pixels_changing: bool,
    dxgi_delivered_after_gdi: bool,
) -> bool {
    extra_vdd_count == 0
        && !is_vdd_display
        && gdi_pixels_changing
        && !dxgi_delivered_after_gdi
}

pub fn should_recover_orphaned_vdd(
    is_vdd_display: bool,
    global_active: bool,
    extra_vdd_count: usize,
) -> bool {
    is_vdd_display && !global_active && extra_vdd_count == 0
}

fn should_treat_as_only_ghost_vdd(
    active_display_count: usize,
    ghost_vdd_count: usize,
    global_active: bool,
    extra_vdd_count: usize,
) -> bool {
    !global_active
        && extra_vdd_count == 0
        && active_display_count > 0
        && ghost_vdd_count == active_display_count
}

fn vdd_display_has_modes(vdd_name: &[WCHAR; 32]) -> bool {
    let mut dm: DEVMODEW = unsafe { zeroed() };
    dm.dmSize = size_of::<DEVMODEW>() as u16;
    unsafe { EnumDisplaySettingsExW(vdd_name.as_ptr(), 0, &mut dm, 0) != FALSE }
}

pub fn has_only_ghost_vdd_displays() -> bool {
    let global_active = is_global_active();
    let extra_count = extra_display_count();
    if global_active || extra_count > 0 {
        return false;
    }
    let mut active_count = 0usize;
    let mut ghost_vdd_count = 0usize;
    let mut i: DWORD = 0;
    loop {
        let mut dd: DISPLAY_DEVICEW = unsafe { zeroed() };
        dd.cb = size_of::<DISPLAY_DEVICEW>() as DWORD;
        if unsafe { EnumDisplayDevicesW(null_mut(), i, &mut dd, 0) } == FALSE {
            break;
        }
        i += 1;
        if dd.StateFlags & DISPLAY_DEVICE_ACTIVE == 0
            || dd.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER != 0
        {
            continue;
        }
        active_count += 1;
        if wide_to_string(&dd.DeviceString).starts_with(VDD_ADAPTER_NAME)
            && !vdd_display_has_modes(&dd.DeviceName)
        {
            ghost_vdd_count += 1;
        }
    }
    should_treat_as_only_ghost_vdd(active_count, ghost_vdd_count, global_active, extra_count)
}

fn reset_parsec_vdd_adapter() -> bool {
    unsafe {
        let mut guid = VDD_ADAPTER_GUID;
        let dev_info = SetupDiGetClassDevsW(
            &mut guid,
            null_mut(),
            null_mut(),
            DIGCF_PRESENT | DIGCF_DEVICEINTERFACE,
        );
        if dev_info == INVALID_HANDLE_VALUE {
            return false;
        }
        let mut dev_data: SP_DEVINFO_DATA = zeroed();
        dev_data.cbSize = size_of::<SP_DEVINFO_DATA>() as DWORD;
        let ok = if SetupDiEnumDeviceInfo(dev_info, 0, &mut dev_data) != FALSE {
            let dis_rc = CM_Disable_DevNode(dev_data.DevInst, 0);
            thread::sleep(Duration::from_millis(300));
            let ena_rc = CM_Enable_DevNode(dev_data.DevInst, 0);
            log::info!(
                "Reset Parsec VDD PnP adapter: disable_rc={dis_rc}, enable_rc={ena_rc}"
            );
            ena_rc == 0
        } else {
            false
        };
        SetupDiDestroyDeviceInfoList(dev_info);
        if ok {
            thread::sleep(Duration::from_millis(500));
        }
        ok
    }
}

pub fn recover_orphaned_display(
    target_width: u32,
    target_height: u32,
    min_hz: u32,
) -> ResultType<bool> {
    if is_global_active() || extra_display_count() > 0 {
        return Ok(false);
    }
    {
        let mut last = LAST_ORPHAN_RECOVERY.lock().unwrap();
        if last
            .as_ref()
            .is_some_and(|ts| ts.elapsed() < VDD_ORPHAN_RECOVERY_COOLDOWN)
        {
            return Ok(false);
        }
        *last = Some(Instant::now());
    }
    *LAST_VDD_FAILURE.lock().unwrap() = None;
    activate_global(target_width, target_height, min_hz)
}

pub fn is_display_parsec_vdd(display_idx: usize) -> bool {
    let Ok(displays) = crate::display_service::try_get_displays() else {
        return false;
    };
    let Some(target) = displays.get(display_idx) else {
        return false;
    };
    let target_name = target.name();
    let mut i: DWORD = 0;
    loop {
        let mut dd: DISPLAY_DEVICEW = unsafe { zeroed() };
        dd.cb = size_of::<DISPLAY_DEVICEW>() as DWORD;
        if unsafe { EnumDisplayDevicesW(null_mut(), i, &mut dd, 0) } == FALSE {
            break;
        }
        i += 1;
        if dd.StateFlags & DISPLAY_DEVICE_ACTIVE != 0
            && wide_to_string(&dd.DeviceName) == target_name
            && wide_to_string(&dd.DeviceString).starts_with(VDD_ADAPTER_NAME)
        {
            return true;
        }
    }
    false
}

fn ensure_extra_vdd_worker() -> ResultType<mpsc::Sender<ExtraVddCmd>> {
    let mut guard = EXTRA_VDD_TX.lock().unwrap();
    if let Some(tx) = guard.as_ref() {
        return Ok(tx.clone());
    }
    let Some(handle) = open_device_handle() else {
        bail!("Parsec Virtual Display driver is not installed or unavailable");
    };
    let (tx, rx) = mpsc::channel::<ExtraVddCmd>();
    let handle_raw = handle as usize;
    thread::spawn(move || {
        let h = handle_raw as HANDLE;
        let mut indices: Vec<u32> = Vec::new();
        loop {
            match rx.recv_timeout(VDD_HEARTBEAT_INTERVAL) {
                Ok(ExtraVddCmd::Add {
                    width,
                    height,
                    hz,
                    reply,
                }) => {
                    let res = (|| -> ResultType<usize> {
                        validate_extra_add_count(indices.len())?;
                        let w = width.clamp(640, 3840);
                        let h_px = height.clamp(480, 3840);
                        let refresh = hz.clamp(60, 240);
                        let existing_vdd = list_active_vdd_display_names();
                        if let Err(err) = write_vdd_preset(w, h_px, refresh) {
                            log::warn!("Failed to write Parsec VDD preset for extra display: {err}");
                        }
                        let Some(idx) = vdd_ioctl(h, VDD_IOCTL_ADD, &[]) else {
                            bail!("Parsec VDD_IOCTL_ADD failed");
                        };
                        let _ = vdd_ioctl(h, VDD_IOCTL_UPDATE, &[]);
                        indices.push(idx);
                        EXTRA_VDD_COUNT.store(indices.len(), Ordering::Relaxed);
                        // Ensure Windows extends onto the newly added virtual monitor while keeping physical displays active.
                        thread::sleep(Duration::from_millis(250));
                        let extend_rc = unsafe {
                            SetDisplayConfig(
                                0,
                                null_mut(),
                                0,
                                null_mut(),
                                SDC_APPLY | SDC_TOPOLOGY_EXTEND | SDC_ALLOW_CHANGES,
                            )
                        };
                        let applied = wait_for_new_vdd_display(
                            &existing_vdd,
                            Duration::from_millis(1500),
                        )
                        .and_then(|vdd_name| apply_extra_vdd_mode(&vdd_name, w, h_px, refresh));
                        log::info!(
                            "Parsec VDD added extra virtual display: index={} req={}x{}@{}Hz applied={:?} total={} extend_rc={}",
                            idx,
                            w,
                            h_px,
                            refresh,
                            applied,
                            indices.len(),
                            extend_rc
                        );
                        Ok(indices.len())
                    })();
                    let _ = reply.send(res);
                }
                Ok(ExtraVddCmd::RemoveOne { reply }) => {
                    if let Some(idx) = indices.pop() {
                        let idx_be = (idx as u16).to_be_bytes();
                        let _ = vdd_ioctl(h, VDD_IOCTL_REMOVE, &idx_be);
                        let _ = vdd_ioctl(h, VDD_IOCTL_UPDATE, &[]);
                        log::info!(
                            "Parsec VDD removed extra virtual display: index={} remaining={}",
                            idx,
                            indices.len()
                        );
                    }
                    EXTRA_VDD_COUNT.store(indices.len(), Ordering::Relaxed);
                    let remaining = indices.len();
                    let _ = reply.send(Ok(remaining));
                    if remaining == 0 {
                        break;
                    }
                }
                Ok(ExtraVddCmd::RemoveAll { reply }) => {
                    for idx in indices.drain(..) {
                        let idx_be = (idx as u16).to_be_bytes();
                        let _ = vdd_ioctl(h, VDD_IOCTL_REMOVE, &idx_be);
                    }
                    let _ = vdd_ioctl(h, VDD_IOCTL_UPDATE, &[]);
                    EXTRA_VDD_COUNT.store(0, Ordering::Relaxed);
                    log::info!("Parsec VDD removed all extra virtual displays");
                    let _ = reply.send(Ok(0));
                    break;
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    if !indices.is_empty() {
                        let _ = vdd_ioctl(h, VDD_IOCTL_UPDATE, &[]);
                    }
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    for idx in indices.drain(..) {
                        let idx_be = (idx as u16).to_be_bytes();
                        let _ = vdd_ioctl(h, VDD_IOCTL_REMOVE, &idx_be);
                    }
                    EXTRA_VDD_COUNT.store(0, Ordering::Relaxed);
                    break;
                }
            }
        }
        unsafe {
            CloseHandle(h);
        }
        let mut g = EXTRA_VDD_TX.lock().unwrap();
        *g = None;
    });
    *guard = Some(tx.clone());
    Ok(tx)
}

pub fn add_extra_display(width: u32, height: u32, hz: u32) -> ResultType<usize> {
    let tx = ensure_extra_vdd_worker()?;
    let (reply_tx, reply_rx) = mpsc::channel();
    if tx
        .send(ExtraVddCmd::Add {
            width,
            height,
            hz,
            reply: reply_tx,
        })
        .is_err()
    {
        *EXTRA_VDD_TX.lock().unwrap() = None;
        let tx2 = ensure_extra_vdd_worker()?;
        let (reply_tx2, reply_rx2) = mpsc::channel();
        tx2.send(ExtraVddCmd::Add {
            width,
            height,
            hz,
            reply: reply_tx2,
        })
        .map_err(|e| hbb_common::anyhow::anyhow!("Parsec VDD worker unavailable: {e}"))?;
        return reply_rx2
            .recv_timeout(Duration::from_secs(10))
            .map_err(|e| hbb_common::anyhow::anyhow!("Parsec VDD add timeout: {e}"))?;
    }
    reply_rx
        .recv_timeout(Duration::from_secs(10))
        .map_err(|e| hbb_common::anyhow::anyhow!("Parsec VDD add timeout: {e}"))?
}

pub fn remove_one_extra_display() -> ResultType<usize> {
    let tx = { EXTRA_VDD_TX.lock().unwrap().clone() };
    let Some(tx) = tx else {
        EXTRA_VDD_COUNT.store(0, Ordering::Relaxed);
        return Ok(0);
    };
    let (reply_tx, reply_rx) = mpsc::channel();
    if tx.send(ExtraVddCmd::RemoveOne { reply: reply_tx }).is_err() {
        *EXTRA_VDD_TX.lock().unwrap() = None;
        EXTRA_VDD_COUNT.store(0, Ordering::Relaxed);
        return Ok(0);
    }
    reply_rx
        .recv_timeout(Duration::from_secs(5))
        .map_err(|e| hbb_common::anyhow::anyhow!("Parsec VDD remove timeout: {e}"))?
}

pub fn remove_all_extra_displays() {
    let tx = { EXTRA_VDD_TX.lock().unwrap().clone() };
    let Some(tx) = tx else {
        EXTRA_VDD_COUNT.store(0, Ordering::Relaxed);
        return;
    };
    let (reply_tx, reply_rx) = mpsc::channel();
    if tx.send(ExtraVddCmd::RemoveAll { reply: reply_tx }).is_ok() {
        let _ = reply_rx.recv_timeout(Duration::from_secs(5));
    } else {
        *EXTRA_VDD_TX.lock().unwrap() = None;
        EXTRA_VDD_COUNT.store(0, Ordering::Relaxed);
    }
}

pub fn notify_local_user_activity() {
    if is_global_active() {
        *LAST_LOCAL_USER_ACTIVITY.lock().unwrap() = Some(Instant::now());
    }
}

fn has_local_user_activity_since(cutoff: Instant) -> bool {
    LAST_LOCAL_USER_ACTIVITY
        .lock()
        .unwrap()
        .is_some_and(|at| at >= cutoff)
}

pub fn is_available() -> bool {
    if let Some(handle) = open_device_handle() {
        unsafe {
            CloseHandle(handle);
        }
        true
    } else {
        false
    }
}

pub fn is_global_active() -> bool {
    GLOBAL_VDD_ACTIVE.load(Ordering::Acquire)
}

pub fn cancel_scheduled_release() {
    GLOBAL_VDD_RELEASE_GEN.fetch_add(1, Ordering::AcqRel);
}

fn should_execute_scheduled_release(current_gen: u64, expected_gen: u64) -> bool {
    current_gen == expected_gen
}

fn release_global_locked() {
    let session = GLOBAL_VDD_SESSION.lock().unwrap().take();
    GLOBAL_VDD_ACTIVE.store(false, Ordering::Release);
    drop(session);
}

fn activate_session_with_reset_retry(
    target_width: u32,
    target_height: u32,
    min_hz: u32,
) -> ResultType<Option<ParsecVddSession>> {
    match ParsecVddSession::activate(target_width, target_height, min_hz) {
        Ok(session) => Ok(session),
        Err(first_err) => {
            log::warn!(
                "Parsec VDD activation failed ({first_err}); resetting Parsec VDD adapter and retrying once"
            );
            if !reset_parsec_vdd_adapter() {
                return Err(first_err);
            }
            ParsecVddSession::activate(target_width, target_height, min_hz)
        }
    }
}

pub fn activate_global(target_width: u32, target_height: u32, min_hz: u32) -> ResultType<bool> {
    cancel_scheduled_release();
    if extra_display_count() > 0 {
        return Ok(false);
    }
    let _lifecycle = GLOBAL_VDD_LIFECYCLE_LOCK.lock().unwrap();
    if LAST_VDD_FAILURE
        .lock()
        .unwrap()
        .is_some_and(|at| at.elapsed() < VDD_FAILURE_COOLDOWN)
    {
        return Ok(false);
    }
    if GLOBAL_VDD_SESSION.lock().unwrap().is_some() {
        return Ok(false);
    }
    match activate_session_with_reset_retry(target_width, target_height, min_hz) {
        Ok(Some(session)) => {
            *GLOBAL_VDD_SESSION.lock().unwrap() = Some(session);
            GLOBAL_VDD_ACTIVE.store(true, Ordering::Release);
            *LAST_VDD_FAILURE.lock().unwrap() = None;
            Ok(true)
        }
        Ok(None) => Ok(false),
        Err(err) => {
            *LAST_VDD_FAILURE.lock().unwrap() = Some(Instant::now());
            Err(err)
        }
    }
}

pub fn release_global() {
    cancel_scheduled_release();
    let _lifecycle = GLOBAL_VDD_LIFECYCLE_LOCK.lock().unwrap();
    release_global_locked();
}

pub fn schedule_release_global() {
    if !is_global_active() {
        return;
    }
    let expected_gen = GLOBAL_VDD_RELEASE_GEN.fetch_add(1, Ordering::AcqRel) + 1;
    let _ = thread::Builder::new()
        .name("parsec-vdd-release".to_string())
        .spawn(move || {
            thread::sleep(VDD_RECONNECT_RELEASE_GRACE);
            if !should_execute_scheduled_release(
                GLOBAL_VDD_RELEASE_GEN.load(Ordering::Acquire),
                expected_gen,
            ) {
                return;
            }
            let _lifecycle = GLOBAL_VDD_LIFECYCLE_LOCK.lock().unwrap();
            if should_execute_scheduled_release(
                GLOBAL_VDD_RELEASE_GEN.load(Ordering::Acquire),
                expected_gen,
            ) {
                release_global_locked();
            }
        });
}

pub fn check_global_physical_wake() -> bool {
    let Ok(_lifecycle) = GLOBAL_VDD_LIFECYCLE_LOCK.try_lock() else {
        return false;
    };
    let should_release = {
        let mut guard = GLOBAL_VDD_SESSION.lock().unwrap();
        guard
            .as_mut()
            .is_some_and(ParsecVddSession::check_physical_monitor_woke_up)
    };
    if should_release {
        cancel_scheduled_release();
        release_global_locked();
        true
    } else {
        false
    }
}

fn sampled_pixel_hash(data: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325 ^ (data.len() as u64);
    for &b in data.iter().step_by(16) {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

pub fn confirm_gdi_pixels_changing(display_idx: usize) -> bool {
    use scrap::{Frame, TraitCapturer, TraitPixelBuffer};

    let Ok(displays) = crate::display_service::try_get_displays() else {
        return false;
    };
    let Some(display) = displays.into_iter().nth(display_idx) else {
        return false;
    };
    let Ok(mut probe) = scrap::Capturer::new(display) else {
        return false;
    };
    if !probe.is_gdi() && !probe.set_gdi() {
        return false;
    }
    probe.release_dxgi_while_using_gdi();
    let first_hash = match probe.frame(Duration::ZERO) {
        Ok(Frame::PixelBuffer(frame)) if !frame.data().is_empty() => {
            sampled_pixel_hash(frame.data())
        }
        _ => return false,
    };
    thread::sleep(Duration::from_millis(125));
    match probe.frame(Duration::ZERO) {
        Ok(Frame::PixelBuffer(frame)) if !frame.data().is_empty() => {
            sampled_pixel_hash(frame.data()) != first_hash
        }
        _ => false,
    }
}

const MIN_VALID_VDD_WIDTH: u32 = 1280;
const MIN_VALID_VDD_HEIGHT: u32 = 720;
const DEFAULT_VDD_WIDTH: u32 = 1920;
const DEFAULT_VDD_HEIGHT: u32 = 1080;

fn is_valid_vdd_resolution(w: u32, h: u32) -> bool {
    w >= MIN_VALID_VDD_WIDTH && h >= MIN_VALID_VDD_HEIGHT
}

fn resolve_vdd_target_mode(
    target_width: u32,
    target_height: u32,
    physical_mode: Option<(u32, u32)>,
    saved_preset: Option<(u32, u32)>,
) -> (u32, u32) {
    if is_valid_vdd_resolution(target_width, target_height) {
        return (target_width, target_height);
    }
    if let Some((pw, ph)) = physical_mode {
        if is_valid_vdd_resolution(pw, ph) {
            return (pw, ph);
        }
    }
    if let Some((sw, sh)) = saved_preset {
        if is_valid_vdd_resolution(sw, sh) {
            return (sw, sh);
        }
    }
    (DEFAULT_VDD_WIDTH, DEFAULT_VDD_HEIGHT)
}

fn read_vdd_preset() -> Option<(u32, u32)> {
    let hklm = RegKey::predef(HKEY_LOCAL_MACHINE);
    let key = hklm.open_subkey(r"SOFTWARE\Parsec\vdd\0").ok()?;
    let w: u32 = key.get_value("width").ok()?;
    let h: u32 = key.get_value("height").ok()?;
    Some((w, h))
}

impl ParsecVddSession {
    pub fn activate(
        target_width: u32,
        target_height: u32,
        min_hz: u32,
    ) -> ResultType<Option<Self>> {
        let Some(handle) = open_device_handle() else {
            return Ok(None);
        };

        let saved_config = snapshot_display_config();
        let saved_physical = snapshot_physical_displays();
        let primary_physical = saved_physical
            .iter()
            .find(|d| d.primary)
            .or_else(|| saved_physical.first());
        let physical_hz = primary_physical
            .map(|d| d.dm.dmDisplayFrequency)
            .unwrap_or(0);
        let physical_mode = primary_physical.map(|d| (d.dm.dmPelsWidth, d.dm.dmPelsHeight));
        let target_hz = physical_hz.max(min_hz).clamp(60, 240);
        let (width, height) = resolve_vdd_target_mode(
            target_width,
            target_height,
            physical_mode,
            read_vdd_preset(),
        );

        if let Err(err) = write_vdd_preset(width, height, target_hz) {
            log::warn!("Failed to write Parsec VDD preset registry entry: {err}");
        }

        let Some(index) = vdd_ioctl(handle, VDD_IOCTL_ADD, &[]) else {
            unsafe {
                CloseHandle(handle);
            }
            bail!("Parsec VDD_IOCTL_ADD failed");
        };
        let _ = vdd_ioctl(handle, VDD_IOCTL_UPDATE, &[]);

        let stop = Arc::new(AtomicBool::new(false));
        let stop_bg = stop.clone();
        let handle_raw = handle as usize;
        let heartbeat = thread::spawn(move || {
            let h = handle_raw as HANDLE;
            while !stop_bg.load(Ordering::Relaxed) {
                let _ = vdd_ioctl(h, VDD_IOCTL_UPDATE, &[]);
                thread::sleep(VDD_HEARTBEAT_INTERVAL);
            }
            let idx_be = (index as u16).to_be_bytes();
            let _ = vdd_ioctl(h, VDD_IOCTL_REMOVE, &idx_be);
            let _ = vdd_ioctl(h, VDD_IOCTL_UPDATE, &[]);
            unsafe {
                CloseHandle(h);
            }
        });

        let mut session = Self {
            stop,
            heartbeat: Some(heartbeat),
            saved_config,
            saved_physical,
            initial_physical_targets: HashSet::new(),
            switched_topology: false,
            activated_at: Instant::now(),
            physical_was_detached: false,
            physical_wake_hits: 0,
        };

        let Some(vdd_name) = wait_for_vdd_display(VDD_ENUM_TIMEOUT) else {
            bail!("Parsec virtual display did not appear within {:?}", VDD_ENUM_TIMEOUT);
        };

        let applied_hz = switch_to_vdd_only(
            &vdd_name,
            width,
            height,
            target_hz,
            &session.saved_physical,
        )?;
        session.switched_topology = true;
        session.activated_at = Instant::now();
        thread::sleep(Duration::from_millis(250));
        session.physical_was_detached = !has_active_physical_display();
        session.initial_physical_targets = query_available_physical_targets();
        *LAST_LOCAL_USER_ACTIVITY.lock().unwrap() = None;
        log::info!(
            "Parsec VDD activated for monitor-off DXGI capture: index={} mode={}x{}@{}Hz physical_detached={} initial_targets={}",
            index,
            width,
            height,
            applied_hz,
            session.physical_was_detached,
            session.initial_physical_targets.len()
        );
        Ok(Some(session))
    }

    pub fn check_physical_monitor_woke_up(&mut self) -> bool {
        if self.activated_at.elapsed() < Duration::from_secs(2) {
            return false;
        }
        let local_activity =
            has_local_user_activity_since(self.activated_at + Duration::from_secs(2));
        if local_activity {
            log::info!(
                "Local physical user input detected while Parsec VDD active; releasing VDD to restore physical monitor"
            );
            return true;
        }
        let woke = if self.physical_was_detached {
            if has_active_physical_display() {
                true
            } else {
                let current_targets = query_available_physical_targets();
                has_new_physical_target(&self.initial_physical_targets, &current_targets)
            }
        } else {
            probe_physical_dxgi_alive()
        };
        if woke {
            self.physical_wake_hits = self.physical_wake_hits.saturating_add(1);
            if self.physical_wake_hits >= 2 {
                log::info!(
                    "Physical monitor woke up (physical_was_detached={}); releasing Parsec VDD",
                    self.physical_was_detached
                );
                return true;
            }
        } else {
            self.physical_wake_hits = 0;
        }
        false
    }
}

impl Drop for ParsecVddSession {
    fn drop(&mut self) {
        // Restore physical displays BEFORE unplugging Parsec VDD so Windows never
        // drops to 0 active displays (which tears down Explorer WorkerW / wallpaper
        // engines, causes "No displays" on reconnect, and resets desktop windows).
        if self.switched_topology {
            restore_physical_displays(self.saved_config.as_ref(), &self.saved_physical);
            thread::sleep(Duration::from_millis(200));
        }
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.heartbeat.take() {
            let _ = handle.join();
        }
        if self.switched_topology {
            thread::sleep(Duration::from_millis(150));
            if !has_active_physical_display()
                && (!self.saved_physical.is_empty() || !query_available_physical_targets().is_empty())
            {
                restore_physical_displays(self.saved_config.as_ref(), &self.saved_physical);
            }
            wake_physical_monitor();
            spawn_wallpaper_refresh();
        }
        *LAST_LOCAL_USER_ACTIVITY.lock().unwrap() = None;
        log::info!(
            "Parsec VDD session released and physical display restored (physical_active={})",
            has_active_physical_display()
        );
    }
}

fn open_device_handle() -> Option<HANDLE> {
    unsafe {
        let mut guid = VDD_ADAPTER_GUID;
        let dev_info = SetupDiGetClassDevsW(
            &mut guid,
            null_mut(),
            null_mut(),
            DIGCF_PRESENT | DIGCF_DEVICEINTERFACE,
        );
        if dev_info == INVALID_HANDLE_VALUE {
            return None;
        }
        let mut result = None;
        let mut idx: DWORD = 0;
        loop {
            let mut iface: SP_DEVICE_INTERFACE_DATA = zeroed();
            iface.cbSize = size_of::<SP_DEVICE_INTERFACE_DATA>() as DWORD;
            if SetupDiEnumDeviceInterfaces(dev_info, null_mut(), &mut guid, idx, &mut iface)
                == FALSE
            {
                break;
            }
            idx += 1;

            let mut required: DWORD = 0;
            SetupDiGetDeviceInterfaceDetailW(
                dev_info,
                &mut iface,
                null_mut(),
                0,
                &mut required,
                null_mut(),
            );
            if required == 0 {
                continue;
            }
            let mut buf = vec![0u8; required as usize];
            let detail = buf.as_mut_ptr() as *mut SP_DEVICE_INTERFACE_DETAIL_DATA_W;
            (*detail).cbSize = size_of::<SP_DEVICE_INTERFACE_DETAIL_DATA_W>() as DWORD;
            if SetupDiGetDeviceInterfaceDetailW(
                dev_info,
                &mut iface,
                detail,
                required,
                null_mut(),
                null_mut(),
            ) == FALSE
            {
                continue;
            }
            let path_ptr = (*detail).DevicePath.as_ptr();
            let handle = CreateFileW(
                path_ptr,
                GENERIC_READ | GENERIC_WRITE,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                null_mut(),
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL
                    | FILE_FLAG_NO_BUFFERING
                    | FILE_FLAG_OVERLAPPED
                    | FILE_FLAG_WRITE_THROUGH,
                null_mut(),
            );
            if !handle.is_null() && handle != INVALID_HANDLE_VALUE {
                result = Some(handle);
                break;
            }
        }
        SetupDiDestroyDeviceInfoList(dev_info);
        result
    }
}

fn vdd_ioctl(handle: HANDLE, code: DWORD, data: &[u8]) -> Option<u32> {
    if handle.is_null() || handle == INVALID_HANDLE_VALUE {
        return None;
    }
    let mut in_buf = [0u8; 32];
    let copy_len = data.len().min(in_buf.len());
    in_buf[..copy_len].copy_from_slice(&data[..copy_len]);
    let mut out_buf: DWORD = 0;
    let mut transferred: DWORD = 0;
    let event = unsafe { CreateEventW(null_mut(), TRUE, FALSE, null_mut()) };
    if event.is_null() {
        return None;
    }
    let mut overlapped: OVERLAPPED = unsafe { zeroed() };
    overlapped.hEvent = event;
    let ok = unsafe {
        let rc = DeviceIoControl(
            handle,
            code,
            in_buf.as_mut_ptr() as _,
            in_buf.len() as DWORD,
            (&mut out_buf as *mut DWORD) as _,
            size_of::<DWORD>() as DWORD,
            null_mut(),
            &mut overlapped,
        );
        if rc != FALSE {
            true
        } else if GetLastError() == ERROR_IO_PENDING {
            WaitForSingleObject(event, VDD_IOCTL_TIMEOUT_MS) == WAIT_OBJECT_0
                && GetOverlappedResult(handle, &mut overlapped, &mut transferred, FALSE) != FALSE
        } else {
            let err = GetLastError();
            if code != VDD_IOCTL_UPDATE {
                log::warn!("Parsec vdd_ioctl(0x{code:08x}) failed: win32_err={err}");
            }
            false
        }
    };
    unsafe {
        CloseHandle(event);
    }
    ok.then_some(out_buf)
}

fn write_vdd_preset(width: u32, height: u32, hz: u32) -> ResultType<()> {
    if !is_valid_vdd_resolution(width, height) {
        log::warn!(
            "Refusing to persist low Parsec VDD preset {}x{}@{}Hz to registry",
            width,
            height,
            hz
        );
        return Ok(());
    }
    let hklm = RegKey::predef(HKEY_LOCAL_MACHINE);
    let (key, _) = hklm.create_subkey(r"SOFTWARE\Parsec\vdd\0")?;
    key.set_value("width", &width)?;
    key.set_value("height", &height)?;
    key.set_value("hz", &hz)?;
    Ok(())
}

fn wide_to_string(buf: &[WCHAR]) -> String {
    let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    String::from_utf16_lossy(&buf[..end])
}

fn snapshot_physical_displays() -> Vec<SavedDisplay> {
    let mut out = Vec::new();
    let mut i: DWORD = 0;
    loop {
        let mut dd: DISPLAY_DEVICEW = unsafe { zeroed() };
        dd.cb = size_of::<DISPLAY_DEVICEW>() as DWORD;
        if unsafe { EnumDisplayDevicesW(null_mut(), i, &mut dd, 0) } == FALSE {
            break;
        }
        i += 1;
        if dd.StateFlags & DISPLAY_DEVICE_ACTIVE == 0
            || dd.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER != 0
        {
            continue;
        }
        if wide_to_string(&dd.DeviceString).starts_with(VDD_ADAPTER_NAME) {
            continue;
        }
        let mut dm: DEVMODEW = unsafe { zeroed() };
        dm.dmSize = size_of::<DEVMODEW>() as u16;
        let ok = unsafe {
            EnumDisplaySettingsExW(dd.DeviceName.as_ptr(), ENUM_CURRENT_SETTINGS, &mut dm, 0)
                != FALSE
                || EnumDisplaySettingsExW(
                    dd.DeviceName.as_ptr(),
                    ENUM_REGISTRY_SETTINGS,
                    &mut dm,
                    0,
                ) != FALSE
        };
        if !ok {
            continue;
        }
        out.push(SavedDisplay {
            name: dd.DeviceName,
            dm,
            primary: (dd.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0,
        });
    }
    out
}

fn list_active_vdd_display_names() -> HashSet<[WCHAR; 32]> {
    let mut out = HashSet::new();
    let mut i: DWORD = 0;
    loop {
        let mut dd: DISPLAY_DEVICEW = unsafe { zeroed() };
        dd.cb = size_of::<DISPLAY_DEVICEW>() as DWORD;
        if unsafe { EnumDisplayDevicesW(null_mut(), i, &mut dd, 0) } == FALSE {
            break;
        }
        i += 1;
        if dd.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER != 0 {
            continue;
        }
        if dd.StateFlags & DISPLAY_DEVICE_ACTIVE != 0
            && wide_to_string(&dd.DeviceString).starts_with(VDD_ADAPTER_NAME)
        {
            out.insert(dd.DeviceName);
        }
    }
    out
}

fn wait_for_new_vdd_display(
    existing: &HashSet<[WCHAR; 32]>,
    timeout: Duration,
) -> Option<[WCHAR; 32]> {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        for name in list_active_vdd_display_names() {
            if !existing.contains(&name) {
                return Some(name);
            }
        }
        thread::sleep(Duration::from_millis(100));
    }
    None
}

fn apply_extra_vdd_mode(
    vdd_name: &[WCHAR; 32],
    width: u32,
    height: u32,
    target_hz: u32,
) -> Option<(u32, u32, u32)> {
    let mut cur_dm: DEVMODEW = unsafe { zeroed() };
    cur_dm.dmSize = size_of::<DEVMODEW>() as u16;
    let has_cur = unsafe {
        EnumDisplaySettingsExW(vdd_name.as_ptr(), ENUM_CURRENT_SETTINGS, &mut cur_dm, 0) != FALSE
    };
    let mut dm = find_best_vdd_mode(vdd_name, width, height, target_hz);
    if has_cur {
        unsafe {
            dm.u1.s2_mut().dmPosition = cur_dm.u1.s2().dmPosition;
        }
    }
    dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
    let rc = unsafe { ChangeDisplaySettingsExW(vdd_name.as_ptr(), &mut dm, NULL as _, 0, null_mut()) };
    if rc == DISP_CHANGE_SUCCESSFUL {
        return Some((dm.dmPelsWidth, dm.dmPelsHeight, dm.dmDisplayFrequency));
    }
    log::warn!(
        "apply_extra_vdd_mode({}x{}@{}Hz) returned rc={rc}; keeping Windows extended mode",
        dm.dmPelsWidth,
        dm.dmPelsHeight,
        dm.dmDisplayFrequency
    );
    None
}

fn wait_for_vdd_display(timeout: Duration) -> Option<[WCHAR; 32]> {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        let mut i: DWORD = 0;
        loop {
            let mut dd: DISPLAY_DEVICEW = unsafe { zeroed() };
            dd.cb = size_of::<DISPLAY_DEVICEW>() as DWORD;
            if unsafe { EnumDisplayDevicesW(null_mut(), i, &mut dd, 0) } == FALSE {
                break;
            }
            i += 1;
            if dd.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER != 0 {
                continue;
            }
            if dd.StateFlags & DISPLAY_DEVICE_ACTIVE != 0
                && wide_to_string(&dd.DeviceString).starts_with(VDD_ADAPTER_NAME)
                && vdd_display_has_modes(&dd.DeviceName)
            {
                return Some(dd.DeviceName);
            }
        }
        thread::sleep(Duration::from_millis(100));
    }
    None
}

fn find_best_vdd_mode(vdd_name: &[WCHAR; 32], width: u32, height: u32, target_hz: u32) -> DEVMODEW {
    let mut best: Option<DEVMODEW> = None;
    let mut mode_num: DWORD = 0;
    loop {
        let mut dm: DEVMODEW = unsafe { zeroed() };
        dm.dmSize = size_of::<DEVMODEW>() as u16;
        if unsafe { EnumDisplaySettingsExW(vdd_name.as_ptr(), mode_num, &mut dm, 0) } == FALSE {
            break;
        }
        mode_num += 1;
        if dm.dmPelsWidth == width && dm.dmPelsHeight == height {
            let replace = match &best {
                None => true,
                Some(prev) => {
                    let prev_ok = prev.dmDisplayFrequency <= target_hz;
                    let cur_ok = dm.dmDisplayFrequency <= target_hz;
                    (cur_ok && !prev_ok)
                        || (cur_ok == prev_ok && dm.dmDisplayFrequency > prev.dmDisplayFrequency)
                }
            };
            if replace {
                best = Some(dm);
            }
        }
    }
    best.unwrap_or_else(|| {
        let mut dm: DEVMODEW = unsafe { zeroed() };
        dm.dmSize = size_of::<DEVMODEW>() as u16;
        unsafe {
            EnumDisplaySettingsExW(vdd_name.as_ptr(), ENUM_CURRENT_SETTINGS, &mut dm, 0);
        }
        dm.dmPelsWidth = width;
        dm.dmPelsHeight = height;
        dm.dmDisplayFrequency = target_hz;
        dm
    })
}

fn should_keep_headless_vdd_on_cds_failure(
    physical_empty: bool,
    cur_width: u32,
    cur_height: u32,
) -> bool {
    physical_empty && is_valid_vdd_resolution(cur_width, cur_height)
}

fn switch_to_vdd_only(
    vdd_name: &[WCHAR; 32],
    width: u32,
    height: u32,
    target_hz: u32,
    physical: &[SavedDisplay],
) -> ResultType<u32> {
    // On the Windows lock screen (Winlogon), ChangeDisplaySettingsExW fails with
    // DISP_CHANGE_FAILED (-1) unless the calling thread is attached to the active desktop.
    let _ = crate::platform::windows::try_change_desktop();
    let mut vdd_dm = find_best_vdd_mode(vdd_name, width, height, target_hz);
    let applied_hz = vdd_dm.dmDisplayFrequency;
    unsafe {
        vdd_dm.u1.s2_mut().dmPosition.x = 0;
        vdd_dm.u1.s2_mut().dmPosition.y = 0;
        vdd_dm.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
        // Apply dynamically without CDS_UPDATEREGISTRY (CDS_NORESET without
        // CDS_UPDATEREGISTRY is rejected by Windows with DISP_CHANGE_BADFLAGS = -4).
        let rc = ChangeDisplaySettingsExW(
            vdd_name.as_ptr(),
            &mut vdd_dm,
            NULL as _,
            CDS_SET_PRIMARY,
            null_mut(),
        );
        if rc != DISP_CHANGE_SUCCESSFUL {
            let mut cur_dm: DEVMODEW = zeroed();
            cur_dm.dmSize = size_of::<DEVMODEW>() as u16;
            let has_cur =
                EnumDisplaySettingsExW(vdd_name.as_ptr(), ENUM_CURRENT_SETTINGS, &mut cur_dm, 0)
                    != FALSE;
            if has_cur
                && should_keep_headless_vdd_on_cds_failure(
                    physical.is_empty(),
                    cur_dm.dmPelsWidth,
                    cur_dm.dmPelsHeight,
                )
            {
                log::warn!(
                    "ChangeDisplaySettingsExW returned rc={rc} in headless/lock-screen mode; keeping active Parsec VDD at {}x{}@{}Hz",
                    cur_dm.dmPelsWidth,
                    cur_dm.dmPelsHeight,
                    cur_dm.dmDisplayFrequency
                );
                return Ok(cur_dm.dmDisplayFrequency);
            }
            bail!("Failed to stage Parsec VDD primary display: rc={rc}");
        }
        for disp in physical {
            let mut detach: DEVMODEW = zeroed();
            detach.dmSize = size_of::<DEVMODEW>() as u16;
            detach.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT;
            let _ = ChangeDisplaySettingsExW(
                disp.name.as_ptr(),
                &mut detach,
                NULL as _,
                0,
                null_mut(),
            );
        }
    }
    Ok(applied_hz)
}

fn has_active_physical_display() -> bool {
    let mut i: DWORD = 0;
    loop {
        let mut dd: DISPLAY_DEVICEW = unsafe { zeroed() };
        dd.cb = size_of::<DISPLAY_DEVICEW>() as DWORD;
        if unsafe { EnumDisplayDevicesW(null_mut(), i, &mut dd, 0) } == FALSE {
            break;
        }
        i += 1;
        if dd.StateFlags & DISPLAY_DEVICE_ACTIVE == 0
            || dd.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER != 0
        {
            continue;
        }
        if !wide_to_string(&dd.DeviceString).starts_with(VDD_ADAPTER_NAME) {
            return true;
        }
    }
    false
}

pub fn probe_display_dxgi_alive(display_idx: usize) -> bool {
    use scrap::TraitCapturer;

    let Ok(displays) = crate::display_service::try_get_displays() else {
        return false;
    };
    let Some(display) = displays.into_iter().nth(display_idx) else {
        return false;
    };
    if let Ok(mut capturer) = scrap::Capturer::new(display) {
        if !capturer.is_gdi() && capturer.probe_frame().is_ok() {
            return true;
        }
    }
    false
}

pub fn probe_physical_dxgi_alive() -> bool {
    use scrap::TraitCapturer;

    let Ok(displays) = crate::display_service::try_get_displays() else {
        return false;
    };
    let mut physical_names = Vec::new();
    let mut i: DWORD = 0;
    loop {
        let mut dd: DISPLAY_DEVICEW = unsafe { zeroed() };
        dd.cb = size_of::<DISPLAY_DEVICEW>() as DWORD;
        if unsafe { EnumDisplayDevicesW(null_mut(), i, &mut dd, 0) } == FALSE {
            break;
        }
        i += 1;
        if dd.StateFlags & DISPLAY_DEVICE_ACTIVE != 0
            && dd.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER == 0
            && !wide_to_string(&dd.DeviceString).starts_with(VDD_ADAPTER_NAME)
        {
            physical_names.push(wide_to_string(&dd.DeviceName));
        }
    }
    for display in displays {
        if !physical_names.iter().any(|name| name == &display.name()) {
            continue;
        }
        if let Ok(mut capturer) = scrap::Capturer::new(display) {
            if !capturer.is_gdi() && capturer.probe_frame().is_ok() {
                return true;
            }
        }
    }
    false
}

fn snapshot_display_config() -> Option<SavedDisplayConfig> {
    unsafe {
        let mut path_count: DWORD = 0;
        let mut mode_count: DWORD = 0;
        if GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut path_count, &mut mode_count) != 0
            || path_count == 0
        {
            return None;
        }
        let mut paths = vec![zeroed::<DISPLAYCONFIG_PATH_INFO>(); path_count as usize];
        let mut modes = vec![zeroed::<DISPLAYCONFIG_MODE_INFO>(); mode_count as usize];
        let rc = QueryDisplayConfig(
            QDC_ONLY_ACTIVE_PATHS,
            &mut path_count,
            paths.as_mut_ptr(),
            &mut mode_count,
            modes.as_mut_ptr(),
            null_mut(),
        );
        if rc != 0 {
            return None;
        }
        paths.truncate(path_count as usize);
        modes.truncate(mode_count as usize);
        Some(SavedDisplayConfig { paths, modes })
    }
}

fn is_physical_output_technology(tech: u32) -> bool {
    const DISPLAYCONFIG_OUTPUT_TECHNOLOGY_MIRACAST: u32 = 15;
    const DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_VIRTUAL: u32 = 17;
    tech != DISPLAYCONFIG_OUTPUT_TECHNOLOGY_OTHER
        && tech != DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_WIRED
        && tech != DISPLAYCONFIG_OUTPUT_TECHNOLOGY_MIRACAST
        && tech != DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_VIRTUAL
}

fn has_new_physical_target(
    initial: &HashSet<PhysicalTargetId>,
    current: &HashSet<PhysicalTargetId>,
) -> bool {
    current.iter().any(|t| !initial.contains(t))
}

fn query_available_physical_targets() -> HashSet<PhysicalTargetId> {
    let mut out = HashSet::new();
    unsafe {
        let mut path_count: DWORD = 0;
        let mut mode_count: DWORD = 0;
        if GetDisplayConfigBufferSizes(QDC_ALL_PATHS, &mut path_count, &mut mode_count) != 0
            || path_count == 0
        {
            return out;
        }
        let mut paths = vec![zeroed::<DISPLAYCONFIG_PATH_INFO>(); path_count as usize];
        let mut modes = vec![zeroed::<DISPLAYCONFIG_MODE_INFO>(); mode_count as usize];
        if QueryDisplayConfig(
            QDC_ALL_PATHS,
            &mut path_count,
            paths.as_mut_ptr(),
            &mut mode_count,
            modes.as_mut_ptr(),
            null_mut(),
        ) != 0
        {
            return out;
        }
        for path in paths.into_iter().take(path_count as usize) {
            if path.targetInfo.targetAvailable != FALSE
                && is_physical_output_technology(path.targetInfo.outputTechnology)
            {
                out.insert((
                    path.targetInfo.adapterId.HighPart,
                    path.targetInfo.adapterId.LowPart,
                    path.targetInfo.id,
                ));
            }
        }
    }
    out
}

fn wake_physical_monitor() {
    unsafe {
        SetThreadExecutionState(ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED);
        let mut result: usize = 0;
        let _ = SendMessageTimeoutW(
            HWND_BROADCAST,
            WM_SYSCOMMAND,
            SC_MONITORPOWER,
            -1,
            SMTO_ABORTIFHUNG,
            500,
            &mut result,
        );
    }
}

fn restore_physical_displays(
    saved_config: Option<&SavedDisplayConfig>,
    physical: &[SavedDisplay],
) {
    // 1. Atomic CCD restore: re-attaches detached monitors in a single kernel commit
    //    without ever dropping to 0 active displays.
    if let Some(cfg) = saved_config {
        if !cfg.paths.is_empty() {
            let rc = unsafe {
                SetDisplayConfig(
                    cfg.paths.len() as DWORD,
                    cfg.paths.as_ptr(),
                    cfg.modes.len() as DWORD,
                    cfg.modes.as_ptr(),
                    SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES,
                )
            };
            if rc == 0 && has_active_physical_display() {
                return;
            }
            log::warn!(
                "SetDisplayConfig saved-topology restore returned rc={rc} (physical_active={})",
                has_active_physical_display()
            );
        }
    }

    // 2. Fallback: ChangeDisplaySettingsExW requires CDS_UPDATEREGISTRY | CDS_NORESET
    //    followed by a NULL commit to re-attach a detached display.
    if !physical.is_empty() {
        unsafe {
            for disp in physical {
                let mut dm = disp.dm;
                dm.dmFields |= DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
                let mut flags = CDS_UPDATEREGISTRY | CDS_NORESET;
                if disp.primary {
                    flags |= CDS_SET_PRIMARY;
                }
                let rc = ChangeDisplaySettingsExW(
                    disp.name.as_ptr(),
                    &mut dm,
                    NULL as _,
                    flags,
                    null_mut(),
                );
                if rc != DISP_CHANGE_SUCCESSFUL {
                    log::warn!("ChangeDisplaySettingsExW restore stage failed: rc={rc}");
                }
            }
            let commit_rc =
                ChangeDisplaySettingsExW(null_mut(), null_mut(), NULL as _, 0, null_mut());
            if commit_rc != DISP_CHANGE_SUCCESSFUL {
                log::warn!("ChangeDisplaySettingsExW restore commit failed: rc={commit_rc}");
            }
        }
    }

    // 3. Last-resort topology restore: include EXTERNAL (desktop HDMI/DP monitors)
    //    and USE_DATABASE_CURRENT, even if `physical` was empty when monitor was off.
    if !has_active_physical_display()
        && (!physical.is_empty() || !query_available_physical_targets().is_empty())
    {
        for flags in [
            SDC_APPLY | SDC_TOPOLOGY_EXTERNAL | SDC_ALLOW_CHANGES,
            SDC_APPLY | SDC_TOPOLOGY_EXTEND | SDC_ALLOW_CHANGES,
            SDC_APPLY | SDC_USE_DATABASE_CURRENT | SDC_ALLOW_CHANGES,
            SDC_APPLY | SDC_TOPOLOGY_INTERNAL | SDC_ALLOW_CHANGES,
        ] {
            let rc = unsafe { SetDisplayConfig(0, null_mut(), 0, null_mut(), flags) };
            if rc == 0 && has_active_physical_display() {
                break;
            }
        }
    }
}

fn find_running_wallpaper_engine_exe() -> Option<String> {
    use hbb_common::sysinfo::System;

    let mut sys = System::new();
    sys.refresh_processes();
    for (_, p) in sys.processes() {
        let name = p.name().to_ascii_lowercase();
        if name == "wallpaper64.exe" || name == "wallpaper32.exe" {
            let exe = p.exe();
            if !exe.as_os_str().is_empty() {
                return Some(exe.to_string_lossy().into_owned());
            }
        }
    }
    None
}

fn spawn_wallpaper_refresh() {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    thread::spawn(|| {
        // Wait for physical display topology to settle before refreshing Wallpaper Engine
        // so it attaches to an active WorkerW instead of a 0-display transition state.
        let deadline = Instant::now() + Duration::from_secs(3);
        while !has_active_physical_display() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(150));
        }
        thread::sleep(Duration::from_millis(500));
        if let Some(exe) = find_running_wallpaper_engine_exe() {
            let _ = std::process::Command::new(&exe)
                .args(["-control", "play"])
                .creation_flags(CREATE_NO_WINDOW)
                .spawn();
            log::info!("Triggered Wallpaper Engine play refresh after physical display restore");
            return;
        }
        let mut buf = [0u16; 512];
        let ok = unsafe {
            SystemParametersInfoW(
                SPI_GETDESKWALLPAPER,
                buf.len() as u32,
                buf.as_mut_ptr() as _,
                0,
            ) != FALSE
        };
        if ok && buf[0] != 0 {
            unsafe {
                SystemParametersInfoW(
                    SPI_SETDESKWALLPAPER,
                    0,
                    buf.as_mut_ptr() as _,
                    SPIF_SENDCHANGE,
                );
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sampled_pixel_hash_distinguishes_static_and_changing_frames() {
        let frame_a = vec![0x42u8; 4096];
        let frame_b = frame_a.clone();
        assert_eq!(sampled_pixel_hash(&frame_a), sampled_pixel_hash(&frame_b));

        let mut frame_c = frame_a.clone();
        frame_c[1024] = 0x99;
        assert_ne!(sampled_pixel_hash(&frame_a), sampled_pixel_hash(&frame_c));
    }

    #[test]
    fn physical_target_detection_ignores_virtual_and_catches_hotplug() {
        // HDMI (5) and DisplayPort (10) are physical; INDIRECT_WIRED (16) and OTHER are virtual.
        assert!(is_physical_output_technology(5));
        assert!(is_physical_output_technology(10));
        assert!(!is_physical_output_technology(
            DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_WIRED
        ));
        assert!(!is_physical_output_technology(
            DISPLAYCONFIG_OUTPUT_TECHNOLOGY_OTHER
        ));

        let initial = HashSet::new();
        let mut after_power_on = HashSet::new();
        after_power_on.insert((0, 0xD7B1, 264));
        assert!(has_new_physical_target(&initial, &after_power_on));
        assert!(!has_new_physical_target(&after_power_on, &after_power_on));
    }

    #[test]
    fn extra_virtual_display_count_respects_cap() {
        for c in 0..MAX_EXTRA_VIRTUAL_DISPLAYS {
            assert!(validate_extra_add_count(c).is_ok());
        }
        assert!(validate_extra_add_count(MAX_EXTRA_VIRTUAL_DISPLAYS).is_err());
        assert!(validate_extra_add_count(MAX_EXTRA_VIRTUAL_DISPLAYS + 2).is_err());
    }

    #[test]
    fn screen_off_vdd_guard_blocks_live_or_extra_vdd_displays() {
        // Real monitor-off: no extra VDD, physical display, GDI pixels moving, DXGI still dead.
        assert!(should_activate_screen_off_vdd(0, false, true, false));
        // Live physical monitor that was static before GDI check: DXGI delivers once pixels move.
        assert!(!should_activate_screen_off_vdd(0, false, true, true));
        // Static screen with no pixel change at all.
        assert!(!should_activate_screen_off_vdd(0, false, false, false));
        // User has extra virtual display(s) active — never detach physical monitor.
        assert!(!should_activate_screen_off_vdd(1, false, true, false));
        // Already capturing a Parsec VDD display — never trigger screen-off VDD switch.
        assert!(!should_activate_screen_off_vdd(0, true, true, false));
    }

    #[test]
    fn decode_extra_display_request_handles_legacy_and_packed_modes() {
        assert_eq!(decode_extra_display_request(0), (1920, 1080, 60));
        assert_eq!(decode_extra_display_request(2), (1920, 1080, 60));

        let pack = |w: u32, h: u32, hz: u32| -> i32 {
            (EXTRA_DISPLAY_CUSTOM_FLAG | ((w / 8) << 21) | ((h / 8) << 12) | (hz << 4)) as i32
        };
        assert_eq!(
            decode_extra_display_request(pack(2560, 1600, 120)),
            (2560, 1600, 120)
        );
        assert_eq!(
            decode_extra_display_request(pack(1920, 864, 120)),
            (1920, 864, 120)
        );
        assert_eq!(
            decode_extra_display_request(pack(1080, 2400, 144)),
            (1080, 2400, 144)
        );
        assert_eq!(
            decode_extra_display_request(pack(3840, 2160, 60)),
            (3840, 2160, 60)
        );
    }

    #[test]
    fn resolve_vdd_target_mode_blocks_640x480_poisoning() {
        assert_eq!(
            resolve_vdd_target_mode(640, 480, Some((2560, 1440)), Some((1920, 1080))),
            (2560, 1440)
        );
        assert_eq!(
            resolve_vdd_target_mode(0, 0, None, Some((2560, 1440))),
            (2560, 1440)
        );
        assert_eq!(
            resolve_vdd_target_mode(640, 480, None, Some((640, 480))),
            (1920, 1080)
        );
        assert_eq!(
            resolve_vdd_target_mode(1920, 1080, None, None),
            (1920, 1080)
        );
    }

    #[test]
    fn orphaned_vdd_detection_distinguishes_managed_and_stale_displays() {
        assert!(should_recover_orphaned_vdd(true, false, 0));
        assert!(!should_recover_orphaned_vdd(true, true, 0));
        assert!(!should_recover_orphaned_vdd(true, false, 1));
        assert!(!should_recover_orphaned_vdd(false, false, 0));
        assert!(should_treat_as_only_ghost_vdd(1, 1, false, 0));
        assert!(!should_treat_as_only_ghost_vdd(1, 1, true, 0));
        assert!(!should_treat_as_only_ghost_vdd(1, 1, false, 1));
        assert!(!should_treat_as_only_ghost_vdd(2, 1, false, 0));
        assert!(!should_treat_as_only_ghost_vdd(0, 0, false, 0));
        assert!(should_keep_headless_vdd_on_cds_failure(true, 1920, 1080));
        assert!(!should_keep_headless_vdd_on_cds_failure(false, 1920, 1080));
        assert!(!should_keep_headless_vdd_on_cds_failure(true, 640, 480));
    }

    #[test]
    fn scheduled_release_generation_cancels_on_reconnect() {
        assert!(should_execute_scheduled_release(4, 4));
        assert!(!should_execute_scheduled_release(5, 4));
        let before = GLOBAL_VDD_RELEASE_GEN.load(Ordering::Acquire);
        cancel_scheduled_release();
        let after = GLOBAL_VDD_RELEASE_GEN.load(Ordering::Acquire);
        assert!(after > before);
        assert!(!should_execute_scheduled_release(after, before));
        assert!(VDD_FAILURE_COOLDOWN <= Duration::from_secs(10));
        assert!(VDD_RECONNECT_RELEASE_GRACE >= Duration::from_secs(3));
    }
}
