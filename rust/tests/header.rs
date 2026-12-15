//! include/fipsnode.h and src/c_api.rs are two copies of one contract: the
//! same functions, and the same return codes.

const HEADER: &str = include_str!("../include/fipsnode.h");
const C_API: &str = include_str!("../src/c_api.rs");

fn header_fns() -> Vec<String> {
    let mut v: Vec<String> = HEADER
        .lines()
        .filter(|l| !l.trim_start().starts_with("//") && !l.contains("typedef"))
        .filter_map(|l| l.find("FipsNode").map(|i| &l[i..]))
        .filter_map(|l| l.split('(').next().filter(|_| l.contains('(')))
        .map(str::to_owned)
        .collect();
    v.sort();
    v
}

fn rust_fns() -> Vec<String> {
    let mut v: Vec<String> = C_API
        .lines()
        .filter_map(|l| l.trim().strip_prefix("pub extern \"C\" fn "))
        .map(|l| l.split('(').next().unwrap().to_owned())
        .collect();
    v.sort();
    v
}

#[test]
fn same_functions() {
    let (h, r) = (header_fns(), rust_fns());
    assert!(h.len() >= 12, "{h:?}");
    assert_eq!(h, r);
}

#[test]
fn same_codes() {
    use fipsnode::c_api::*;
    for (code, name) in [
        (FIPSNODE_OK, "0 ok"),
        (FIPSNODE_ERR_CONFIG, "-1 config"),
        (FIPSNODE_ERR_RUNNING, "-2 already running"),
        (FIPSNODE_ERR_NOT_RUNNING, "-3 not running"),
        (FIPSNODE_ERR_START, "-4 the node would not start"),
        (FIPSNODE_ERR_NOT_ALLOWED, "-5 control command not allowed"),
        (FIPSNODE_ERR_CONTROL, "-6 the node answered"),
        (FIPSNODE_ERR_FULL, "-7 the node's queue is full"),
        (FIPSNODE_ERR_NOT_IPV6, "-8 not an IPv6 packet"),
        (FIPSNODE_ERR_INTERNAL, "-9 internal error"),
    ] {
        assert!(name.starts_with(&code.to_string()), "{code} vs {name}");
        assert!(HEADER.contains(&format!("//   {name}")) || HEADER.contains(&format!("//    {name}")), "header lacks {name:?}");
    }
}
