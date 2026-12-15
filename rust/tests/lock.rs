//! The engine pin: btcforplebs/fips `combined` at engine/PIN, checked out
//! clean, one copy of it, and the README naming the same commit.

use std::path::Path;
use std::process::Command;

const LOCK: &str = include_str!("../Cargo.lock");
const PIN: &str = include_str!("../engine/PIN");
const README: &str = include_str!("../README.md");

fn pin() -> &'static str {
    let sha = PIN.trim();
    assert!(sha.len() == 40 && sha.bytes().all(|b| b.is_ascii_hexdigit()), "engine/PIN: {sha:?}");
    sha
}

fn git(args: &[&str]) -> String {
    let src = Path::new(env!("CARGO_MANIFEST_DIR")).join("engine/src");
    let out = Command::new("git").arg("-C").arg(&src).args(args).output().expect("git");
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8(out.stdout).unwrap().trim().to_owned()
}

#[test]
fn one_fips_in_the_lock() {
    let n = LOCK.split("[[package]]").filter(|p| p.contains("\nname = \"fips-mesh\"\n") || p.contains("\nname = \"fips\"\n")).count();
    assert_eq!(n, 1);
}

/// engine/src is what fetch.sh makes: exactly the pinned commit, with no
/// local edits (a stale or hand-edited engine fails here).
#[test]
fn engine_is_the_pinned_commit() {
    assert_eq!(git(&["rev-parse", "HEAD"]), pin(), "engine/src is not engine/PIN; run engine/fetch.sh");
    assert_eq!(git(&["status", "--porcelain", "--untracked-files=no"]), "", "engine/src has local edits");
}

#[test]
fn readme_names_the_same_pin() {
    // The README also names the upstream master commit, so match the sentence
    // that names the pin, not the bare sha.
    let line = format!("`combined` at\n`{}`", pin());
    assert!(README.contains(&line), "README.md does not name engine/PIN {} as the combined commit", pin());
}

/// smoltcp came back for `stream` only (src/stream.rs, the FIPS VNC REQS
/// design: the node ends a mesh TCP for an app); the vault's relay, fips-tcp
/// and JNI stay out.
#[test]
fn no_vault_crates_linked() {
    for gone in ["web-relay-vault", "fips-tcp", "jni"] {
        assert!(!LOCK.contains(&format!("\nname = \"{gone}\"\n")), "{gone} is still in the lock");
    }
}
