//! C ABI (`include/fipsnode.h`): one node per process, for the packet tunnel
//! extension. Strings returned are the caller's, freed with
//! `FipsNodeFreeString`. No panic crosses into Swift: each call catches it.

use std::ffi::{CStr, CString, c_char, c_void};
use std::sync::{Mutex, RwLock};
use std::time::Duration;

use zeroize::Zeroizing;

use crate::{FipsNode, SendError, Status};

pub const FIPSNODE_OK: i32 = 0;
pub const FIPSNODE_ERR_CONFIG: i32 = -1;
pub const FIPSNODE_ERR_RUNNING: i32 = -2;
pub const FIPSNODE_ERR_NOT_RUNNING: i32 = -3;
pub const FIPSNODE_ERR_START: i32 = -4;
pub const FIPSNODE_ERR_NOT_ALLOWED: i32 = -5;
pub const FIPSNODE_ERR_CONTROL: i32 = -6;
pub const FIPSNODE_ERR_FULL: i32 = -7;
pub const FIPSNODE_ERR_NOT_IPV6: i32 = -8;
pub const FIPSNODE_ERR_INTERNAL: i32 = -9;

pub type FipsNodePacketFn = Option<unsafe extern "C" fn(ctx: *mut c_void, packet: *const u8, len: usize)>;
pub type FipsNodeLogFn = Option<unsafe extern "C" fn(ctx: *mut c_void, line: *const c_char)>;

/// The app's context pointer. The app promises (header) that it stays valid
/// until `FipsNodeStop` returns and may be used from the node's own threads.
struct Ctx(*mut c_void);
// SAFETY: see above; we only pass it back to the app's own callback.
unsafe impl Send for Ctx {}

/// Serialises start and stop; `NODE` is only held for a swap or a call.
static LIFECYCLE: Mutex<()> = Mutex::new(());
static NODE: RwLock<Option<FipsNode>> = RwLock::new(None);

fn arg(p: *const c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    // SAFETY: non-null, and the caller passes a NUL-terminated string.
    unsafe { CStr::from_ptr(p) }.to_str().ok().map(str::to_owned)
}

fn out(s: impl Into<Vec<u8>>) -> *mut c_char {
    let mut bytes = s.into();
    bytes.retain(|&b| b != 0);
    CString::new(bytes).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

/// Write `msg` to `*slot` if the caller gave one.
fn set(slot: *mut *mut c_char, msg: impl Into<Vec<u8>>) {
    if !slot.is_null() {
        // SAFETY: non-null; the caller owns the slot.
        unsafe { *slot = out(msg) };
    }
}

fn guarded<T>(fallback: T, f: impl FnOnce() -> T + std::panic::UnwindSafe) -> T {
    std::panic::catch_unwind(f).unwrap_or(fallback)
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeSetLogCallback(cb: FipsNodeLogFn, ctx: *mut c_void, filter: *const c_char) {
    let filter = arg(filter).unwrap_or_else(|| "info".into());
    let ctx = Ctx(ctx);
    guarded((), move || {
        let sink: Option<crate::LogSink> = cb.map(|cb| {
            Box::new(move |line: &str| {
                let ctx = &ctx;
                if let Ok(c) = CString::new(line.replace('\0', "")) {
                    // SAFETY: the app's callback and context, per the header.
                    unsafe { cb(ctx.0, c.as_ptr()) };
                }
            }) as crate::LogSink
        });
        crate::set_log_sink(sink, &filter);
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeStart(
    nsec: *const c_char,
    config_yaml: *const c_char,
    on_packet: FipsNodePacketFn,
    ctx: *mut c_void,
    error_out: *mut *mut c_char,
) -> i32 {
    crate::logging::init("info");
    let Some(nsec) = arg(nsec).map(Zeroizing::new) else {
        set(error_out, "no mesh key");
        return FIPSNODE_ERR_CONFIG;
    };
    let Some(cb) = on_packet else {
        set(error_out, "no packet callback");
        return FIPSNODE_ERR_CONFIG;
    };
    let yaml = Zeroizing::new(arg(config_yaml).unwrap_or_default());
    // Config and key errors are the user's to fix; tell them apart from a
    // node that would not start.
    if let Err(e) = crate::npub_of(&nsec) {
        set(error_out, format!("{e:#}"));
        return FIPSNODE_ERR_CONFIG;
    }
    if let Err(e) = crate::config::parse(&yaml) {
        set(error_out, format!("{e:#}"));
        return FIPSNODE_ERR_CONFIG;
    }
    let ctx = Ctx(ctx);
    guarded(FIPSNODE_ERR_INTERNAL, move || {
        let _life = LIFECYCLE.lock().unwrap_or_else(|e| e.into_inner());
        if NODE.read().unwrap_or_else(|e| e.into_inner()).is_some() {
            set(error_out, "already running; stop it first");
            return FIPSNODE_ERR_RUNNING;
        }
        let sink = Box::new(move |pkt: &[u8]| {
            let ctx = &ctx;
            // SAFETY: the app's callback and context, per the header.
            unsafe { cb(ctx.0, pkt.as_ptr(), pkt.len()) };
        });
        match FipsNode::start(&nsec, &yaml, sink) {
            Ok(node) => {
                *NODE.write().unwrap_or_else(|e| e.into_inner()) = Some(node);
                FIPSNODE_OK
            }
            Err(e) => {
                tracing::warn!("fipsnode start failed: {e:#}");
                set(error_out, format!("{e:#}"));
                FIPSNODE_ERR_START
            }
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeSendPacket(packet: *const u8, len: usize) -> i32 {
    if packet.is_null() {
        return FIPSNODE_ERR_NOT_IPV6;
    }
    // SAFETY: the caller passes `len` readable bytes at `packet`.
    let pkt = unsafe { std::slice::from_raw_parts(packet, len) };
    guarded(FIPSNODE_ERR_INTERNAL, || {
        let node = NODE.read().unwrap_or_else(|e| e.into_inner());
        let Some(node) = node.as_ref() else { return FIPSNODE_ERR_NOT_RUNNING };
        match node.send_packet(pkt) {
            Ok(()) => FIPSNODE_OK,
            Err(SendError::NotIpv6) => FIPSNODE_ERR_NOT_IPV6,
            Err(SendError::Full) => FIPSNODE_ERR_FULL,
            Err(SendError::Stopped) => FIPSNODE_ERR_NOT_RUNNING,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeStatusJSON() -> *mut c_char {
    let json = guarded(Status::stopped().to_json(), || {
        // try_read: never wait behind a stop on the caller's (main) thread.
        match NODE.try_read() {
            Ok(n) => n.as_ref().map_or_else(Status::stopped, FipsNode::status).to_json(),
            Err(std::sync::TryLockError::Poisoned(e)) => {
                e.into_inner().as_ref().map_or_else(Status::stopped, FipsNode::status).to_json()
            }
            Err(std::sync::TryLockError::WouldBlock) => "{\"running\":false,\"busy\":true}".into(),
        }
    });
    out(json)
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeControl(
    command: *const c_char,
    params_json: *const c_char,
    timeout_ms: u32,
    result_out: *mut *mut c_char,
) -> i32 {
    let Some(command) = arg(command) else { return FIPSNODE_ERR_NOT_ALLOWED };
    if !crate::control_allowed(&command) {
        set(result_out, format!("control command {command:?} is not allowed"));
        return FIPSNODE_ERR_NOT_ALLOWED;
    }
    let params = match arg(params_json).filter(|p| !p.trim().is_empty()) {
        None => serde_json::Value::Null,
        Some(p) => match serde_json::from_str(&p) {
            Ok(v) => v,
            Err(e) => {
                set(result_out, format!("params: {e}"));
                return FIPSNODE_ERR_CONFIG;
            }
        },
    };
    let timeout = Duration::from_millis(timeout_ms.into());
    guarded(FIPSNODE_ERR_INTERNAL, move || {
        let node = NODE.read().unwrap_or_else(|e| e.into_inner());
        let Some(node) = node.as_ref() else { return FIPSNODE_ERR_NOT_RUNNING };
        match node.control(&command, params, timeout) {
            Ok(data) => {
                set(result_out, data.to_string());
                FIPSNODE_OK
            }
            Err(e) => {
                set(result_out, format!("{e:#}"));
                FIPSNODE_ERR_CONTROL
            }
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeSetListenPorts(ports: *const u16, count: usize) -> i32 {
    if ports.is_null() && count > 0 {
        return FIPSNODE_ERR_CONFIG;
    }
    let ports: Vec<u16> = if count == 0 {
        Vec::new()
    } else {
        // SAFETY: the caller passes `count` readable u16s at `ports`.
        unsafe { std::slice::from_raw_parts(ports, count) }.to_vec()
    };
    guarded(FIPSNODE_ERR_INTERNAL, move || {
        // try_read: the bridge calls this on its socket queue; mid start/stop
        // counts as not running rather than waiting behind it.
        let node = match NODE.try_read() {
            Ok(n) => n,
            Err(std::sync::TryLockError::Poisoned(e)) => e.into_inner(),
            Err(std::sync::TryLockError::WouldBlock) => return FIPSNODE_ERR_NOT_RUNNING,
        };
        let Some(node) = node.as_ref() else { return FIPSNODE_ERR_NOT_RUNNING };
        node.set_listen_ports(&ports);
        FIPSNODE_OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeStream(npub: *const c_char, port: u16, result_out: *mut *mut c_char) -> i32 {
    let Some(npub) = arg(npub) else {
        set(result_out, "no npub");
        return FIPSNODE_ERR_CONFIG;
    };
    guarded(FIPSNODE_ERR_INTERNAL, move || {
        // try_read, as FipsNodeSetListenPorts: never wait behind a start/stop.
        let node = match NODE.try_read() {
            Ok(n) => n,
            Err(std::sync::TryLockError::Poisoned(e)) => e.into_inner(),
            Err(std::sync::TryLockError::WouldBlock) => return FIPSNODE_ERR_NOT_RUNNING,
        };
        let Some(node) = node.as_ref() else { return FIPSNODE_ERR_NOT_RUNNING };
        match node.stream(&npub, port) {
            Ok(o) => {
                set(result_out, serde_json::json!({"port": o.port, "token": o.token, "proof": o.proof}).to_string());
                FIPSNODE_OK
            }
            Err(e) => {
                set(result_out, format!("{e:#}"));
                FIPSNODE_ERR_CONFIG
            }
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeNetworkChanged() {
    guarded((), || {
        if let Some(n) = NODE.read().unwrap_or_else(|e| e.into_inner()).as_ref() {
            n.network_changed();
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeStop() {
    guarded((), || {
        let _life = LIFECYCLE.lock().unwrap_or_else(|e| e.into_inner());
        let node = NODE.write().unwrap_or_else(|e| e.into_inner()).take();
        // Shut down outside the write lock, so a status poll is not stuck behind it.
        drop(node);
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeGenerateNsec() -> *mut c_char {
    guarded(None, || Some(crate::generate_nsec())).map_or(std::ptr::null_mut(), out)
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeNpub(nsec: *const c_char) -> *mut c_char {
    let Some(nsec) = arg(nsec).map(Zeroizing::new) else { return std::ptr::null_mut() };
    guarded(None, move || crate::npub_of(&nsec).ok()).map_or(std::ptr::null_mut(), out)
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeAddress(nsec: *const c_char) -> *mut c_char {
    let Some(nsec) = arg(nsec).map(Zeroizing::new) else { return std::ptr::null_mut() };
    guarded(None, move || crate::address_of(&nsec).ok().map(|a| a.to_string())).map_or(std::ptr::null_mut(), out)
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeValidateConfig(config_yaml: *const c_char, error_out: *mut *mut c_char) -> i32 {
    let yaml = Zeroizing::new(arg(config_yaml).unwrap_or_default());
    guarded(FIPSNODE_ERR_INTERNAL, move || match crate::config::parse(&yaml) {
        Ok(_) => FIPSNODE_OK,
        Err(e) => {
            set(error_out, format!("{e:#}"));
            FIPSNODE_ERR_CONFIG
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn FipsNodeFreeString(s: *mut c_char) {
    if !s.is_null() {
        // SAFETY: `s` came from `CString::into_raw` in `out`.
        drop(unsafe { CString::from_raw(s) });
    }
}
