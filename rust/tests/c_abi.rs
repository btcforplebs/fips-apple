//! The C ABI as Swift sees it: one node per process, strings freed by the
//! caller, codes from include/fipsnode.h. One test function, because the
//! node is process-wide and test functions run in parallel.

use std::ffi::{CStr, CString, c_char, c_void};
use std::net::UdpSocket;
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicUsize, Ordering};

use fipsnode::c_api::*;

fn take(s: *mut c_char) -> String {
    assert!(!s.is_null());
    let v = unsafe { CStr::from_ptr(s) }.to_str().unwrap().to_owned();
    FipsNodeFreeString(s);
    v
}

unsafe extern "C" fn count_packets(ctx: *mut c_void, _p: *const u8, len: usize) {
    assert!(len >= 40);
    unsafe { &*(ctx as *const AtomicUsize) }.fetch_add(1, Ordering::SeqCst);
}

#[test]
fn c_abi_lifecycle() {
    // Keys.
    let nsec = take(FipsNodeGenerateNsec());
    let c_nsec = CString::new(nsec.clone()).unwrap();
    let npub = take(FipsNodeNpub(c_nsec.as_ptr()));
    assert!(npub.starts_with("npub1"));
    let addr = take(FipsNodeAddress(c_nsec.as_ptr()));
    assert!(addr.starts_with("fd"), "{addr}");
    let bad = CString::new("nsec1bad").unwrap();
    assert!(FipsNodeNpub(bad.as_ptr()).is_null());

    // Config validation.
    let mut err: *mut c_char = null_mut();
    let keyed = CString::new("node:\n  identity:\n    nsec: x\n").unwrap();
    assert_eq!(FipsNodeValidateConfig(keyed.as_ptr(), &mut err), FIPSNODE_ERR_CONFIG);
    assert!(take(err).contains("mesh key"));
    assert_eq!(FipsNodeValidateConfig(null(), null_mut()), FIPSNODE_OK, "empty is the default node");

    // Not running yet.
    assert!(take(FipsNodeStatusJSON()).contains("\"running\":false"));
    assert_eq!(FipsNodeSendPacket([0x60u8; 40].as_ptr(), 40), FIPSNODE_ERR_NOT_RUNNING);
    let show = CString::new("show_status").unwrap();
    assert_eq!(FipsNodeControl(show.as_ptr(), null(), 1000, null_mut()), FIPSNODE_ERR_NOT_RUNNING);

    // Start: bad key and missing callback are config errors.
    let port = UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let yaml = CString::new(format!(
        "node:\n  rendezvous:\n    nostr:\n      enabled: false\ndns:\n  enabled: false\ntransports:\n  udp:\n    bind_addr: \"127.0.0.1:{port}\"\npeers: []\n"
    ))
    .unwrap();
    let packets = AtomicUsize::new(0);
    let ctx = &packets as *const AtomicUsize as *mut c_void;
    let mut err: *mut c_char = null_mut();
    assert_eq!(FipsNodeStart(bad.as_ptr(), yaml.as_ptr(), Some(count_packets), ctx, &mut err), FIPSNODE_ERR_CONFIG);
    take(err);
    assert_eq!(FipsNodeStart(c_nsec.as_ptr(), yaml.as_ptr(), None, ctx, null_mut()), FIPSNODE_ERR_CONFIG);

    assert_eq!(FipsNodeStart(c_nsec.as_ptr(), yaml.as_ptr(), Some(count_packets), ctx, null_mut()), FIPSNODE_OK);
    let mut err: *mut c_char = null_mut();
    assert_eq!(FipsNodeStart(c_nsec.as_ptr(), yaml.as_ptr(), Some(count_packets), ctx, &mut err), FIPSNODE_ERR_RUNNING);
    take(err);

    let status: serde_json::Value = serde_json::from_str(&take(FipsNodeStatusJSON())).unwrap();
    assert_eq!(status["running"], true);
    assert_eq!(status["npub"], npub.as_str());
    assert_eq!(status["address"], addr.as_str());

    // Control: allowed, not allowed, bad params.
    let mut res: *mut c_char = null_mut();
    assert_eq!(FipsNodeControl(show.as_ptr(), null(), 5000, &mut res), FIPSNODE_OK);
    let data: serde_json::Value = serde_json::from_str(&take(res)).unwrap();
    assert!(data.to_string().contains(&npub), "show_status names the node: {data}");
    let add = CString::new("add_peer").unwrap();
    let mut res: *mut c_char = null_mut();
    assert_eq!(FipsNodeControl(add.as_ptr(), null(), 1000, &mut res), FIPSNODE_ERR_NOT_ALLOWED);
    take(res);
    let junk = CString::new("{not json").unwrap();
    let mut res: *mut c_char = null_mut();
    assert_eq!(FipsNodeControl(show.as_ptr(), junk.as_ptr(), 1000, &mut res), FIPSNODE_ERR_CONFIG);
    take(res);

    // Packets: IPv4 refused; one to an unknown mesh address comes back as ICMPv6.
    assert_eq!(FipsNodeSendPacket([0x45u8; 60].as_ptr(), 60), FIPSNODE_ERR_NOT_IPV6);
    assert_eq!(FipsNodeSendPacket(null(), 0), FIPSNODE_ERR_NOT_IPV6);
    let src: std::net::Ipv6Addr = addr.parse().unwrap();
    let mut p = vec![0u8; 48];
    p[0] = 0x60;
    p[4..6].copy_from_slice(&8u16.to_be_bytes());
    p[6] = 17;
    p[7] = 64;
    p[8..24].copy_from_slice(&src.octets());
    p[24..40].copy_from_slice(&"fd12:3456:789a::1".parse::<std::net::Ipv6Addr>().unwrap().octets());
    p[44..46].copy_from_slice(&8u16.to_be_bytes());
    assert_eq!(FipsNodeSendPacket(p.as_ptr(), p.len()), FIPSNODE_OK);
    let end = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while packets.load(Ordering::SeqCst) == 0 && std::time::Instant::now() < end {
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    assert!(packets.load(Ordering::SeqCst) > 0, "callback never fired");

    FipsNodeNetworkChanged();
    FipsNodeStop();
    FipsNodeStop(); // idempotent
    assert!(take(FipsNodeStatusJSON()).contains("\"running\":false"));
    FipsNodeFreeString(null_mut());
}
