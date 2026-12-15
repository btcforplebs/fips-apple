//! The node YAML the app hands us, checked and adjusted for a packet tunnel.
//!
//! The YAML is the user's (the app's settings screen writes it), so this
//! module changes as little as it can. What it does change, and why:
//!
//! - **No key in the YAML.** The engine reads no key from its config: the
//!   mesh key is passed to `Node::with_identity` on its own. A YAML that
//!   names one (`node.identity.nsec`, removed upstream) is refused, so nobody
//!   pastes a key into the settings and believes the node runs under it.
//! - **Control socket off.** `node.control` binds a unix socket under a
//!   runtime dir or `/tmp`, which a sandboxed extension cannot write, and the
//!   node would fail to start. The app talks to the node through
//!   [`crate::control`] instead, so the socket is forced off.
//! - **Our rendezvous relays.** Upstream's built-in relay lists
//!   (`node.rendezvous.nostr.advert_relays` / `dm_relays`) are damus, nos.lol
//!   and offchain.pub; Logen has banned the first two. When the YAML names no
//!   list, [`DEFAULT_RELAYS`] is written in before parsing. A list the user
//!   does name (even an empty one) is left exactly as written.
//! - **`inbound_from:` is ours.** A top-level list of npubs that may open
//!   new flows to the phone ([`crate::filter`]). The tunnel writes it in from
//!   what the app sends: the user's own peers, never the public nodes the
//!   starter lists. It is taken out before the engine sees the YAML. Absent
//!   means nobody: a public node in `peers:` is not trusted by default.
//! - **No system TUN.** The tunnel owns the TUN; `enable_app_owned_tun`
//!   makes the engine skip creating one whatever `tun.*` says.

use anyhow::{Context, Result};
use fips::Config;

/// The rendezvous relays a node uses when its YAML names none. The settings
/// screen should show these as the defaults.
pub const DEFAULT_RELAYS: [&str; 2] = ["wss://relay.primal.net", "wss://relay.btcforplebs.com"];

/// The `node.rendezvous.nostr` lists [`DEFAULT_RELAYS`] fills when unset.
const RELAY_LISTS: [&str; 2] = ["advert_relays", "dm_relays"];

/// Fill each unset relay list under `node.rendezvous.nostr` with
/// [`DEFAULT_RELAYS`]. Fails (for the user) if a level is not a mapping.
fn fill_default_relays(raw: &mut serde_yaml::Value) -> Result<()> {
    use serde_yaml::{Mapping, Value};
    let mut level: &mut Value = raw;
    for (key, path) in [("node", "node"), ("rendezvous", "node.rendezvous"), ("nostr", "node.rendezvous.nostr")] {
        let map = level
            .as_mapping_mut()
            .with_context(|| format!("{} must be a mapping", path.rsplit_once('.').map_or("node config", |p| p.0)))?;
        let entry = map.entry(Value::from(key)).or_insert_with(|| Value::Mapping(Mapping::new()));
        if entry.is_null() {
            *entry = Value::Mapping(Mapping::new());
        }
        level = entry;
    }
    let nostr = level.as_mapping_mut().context("node.rendezvous.nostr must be a mapping")?;
    for list in RELAY_LISTS {
        let k = Value::from(list);
        if nostr.get(&k).map_or(true, Value::is_null) {
            nostr.insert(k, Value::Sequence(DEFAULT_RELAYS.iter().map(|r| Value::from(*r)).collect()));
        }
    }
    Ok(())
}

/// The top-level key [`parse_with_inbound`] takes out (see the module docs).
pub const INBOUND_KEY: &str = "inbound_from";

/// Parse, refuse a key, force the control socket off, and validate. Any
/// error is meant for the user (the settings screen shows it).
pub fn parse(yaml: &str) -> Result<Config> {
    parse_with_inbound(yaml).map(|(c, _)| c)
}

/// [`parse`], plus the `inbound_from:` npubs (trimmed, as written; empty when
/// the key is absent).
pub fn parse_with_inbound(yaml: &str) -> Result<(Config, Vec<String>)> {
    let mut raw: serde_yaml::Value = if yaml.trim().is_empty() {
        serde_yaml::Value::Mapping(Default::default())
    } else {
        serde_yaml::from_str(yaml).context("node config is not valid YAML")?
    };
    anyhow::ensure!(
        raw.is_mapping() || raw.is_null(),
        "node config must be a YAML mapping (node:, transports:, peers: ...)"
    );
    if let Some(identity) = raw.get("node").and_then(|n| n.get("identity")) {
        for key in ["nsec", "key", "secret_key", "key_file"] {
            anyhow::ensure!(
                identity.get(key).is_none(),
                "node.identity.{key} is not read here: the mesh key is set in the app, not in the config"
            );
        }
    }
    if raw.is_null() {
        raw = serde_yaml::Value::Mapping(Default::default());
    }
    let inbound = match raw.as_mapping_mut().and_then(|m| m.remove(INBOUND_KEY)) {
        None | Some(serde_yaml::Value::Null) => Vec::new(),
        Some(serde_yaml::Value::Sequence(list)) => list
            .iter()
            .map(|v| v.as_str().map(|s| s.trim().to_owned()))
            .collect::<Option<Vec<_>>>()
            .with_context(|| format!("{INBOUND_KEY} must be a list of npubs"))?,
        Some(_) => anyhow::bail!("{INBOUND_KEY} must be a list of npubs"),
    };
    fill_default_relays(&mut raw)?;
    let mut config: Config = serde_yaml::from_value(raw).context("node config")?;
    config.node.control.enabled = false;
    // The `.fips` responder is only reached from inside this process
    // (src/dns.rs), so unless the YAML names a port it takes any free one:
    // the engine's fixed default (5354) is one port for the whole phone, and
    // a second app running a node would take it.
    config.dns.port.get_or_insert(0);
    // Parsing alone accepts entries the node later drops (a malformed peer
    // npub, say); validate so the user hears about them now.
    config.validate().context("node config")?;
    Ok((config, inbound))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_yaml_is_the_default_node_with_control_off() {
        let c = parse("").unwrap();
        assert!(!c.node.control.enabled);
        assert!(Config::default().node.control.enabled, "the default must be on, or this test proves nothing");
    }

    #[test]
    fn inbound_from_is_taken_out_and_returned() {
        let (c, inbound) = parse_with_inbound("inbound_from:\n  - \" npub1x \"\n  - npub1y\nnode:\n  control:\n    enabled: false\n").unwrap();
        assert_eq!(inbound, vec!["npub1x", "npub1y"]);
        assert!(!c.node.control.enabled);
        assert!(parse_with_inbound("node: {}\n").unwrap().1.is_empty(), "absent is nobody");
        assert!(parse_with_inbound("inbound_from: npub1x\n").is_err(), "a scalar is refused");
        assert!(parse_with_inbound("inbound_from: [1]\n").is_err(), "a number is refused");
    }

    #[test]
    fn control_socket_is_forced_off_even_when_asked_for() {
        let c = parse("node:\n  control:\n    enabled: true\n").unwrap();
        assert!(!c.node.control.enabled);
    }

    #[test]
    fn a_key_in_the_yaml_is_refused() {
        let e = parse("node:\n  identity:\n    nsec: nsec1abc\n").unwrap_err();
        assert!(format!("{e:#}").contains("node.identity.nsec"), "{e:#}");
    }

    #[test]
    fn identity_persistent_alone_is_fine() {
        parse("node:\n  identity:\n    persistent: false\n").unwrap();
    }

    #[test]
    fn malformed_yaml_is_an_error_not_a_default() {
        assert!(parse("node: [unclosed").is_err());
        assert!(parse("- a\n- list\n").is_err());
    }

    const BANNED: [&str; 2] = ["damus", "nos.lol"];

    fn assert_ours(list: &[String]) {
        assert_eq!(list, DEFAULT_RELAYS.map(String::from).as_slice());
    }

    #[test]
    fn upstream_defaults_are_banned_relays_or_this_proves_nothing() {
        let up = Config::default().node.rendezvous.nostr;
        for list in [&up.advert_relays, &up.dm_relays] {
            assert!(BANNED.iter().all(|b| list.iter().any(|r| r.contains(b))), "{list:?}");
        }
    }

    #[test]
    fn no_relays_named_means_ours_never_upstreams() {
        for yaml in [
            "",
            "~\n",
            "node:\n",
            "node:\n  leaf_only: true\n",
            "node:\n  rendezvous:\n",
            "node:\n  rendezvous:\n    nostr:\n      enabled: true\n",
            "node:\n  rendezvous:\n    nostr:\n      advert_relays:\n",
        ] {
            let n = parse(yaml).unwrap_or_else(|e| panic!("{yaml:?}: {e:#}")).node.rendezvous.nostr;
            assert_ours(&n.advert_relays);
            assert_ours(&n.dm_relays);
            for r in n.advert_relays.iter().chain(&n.dm_relays) {
                assert!(!BANNED.iter().any(|b| r.contains(b)), "{yaml:?}: {r}");
            }
        }
    }

    #[test]
    fn relays_the_user_names_are_kept_and_only_the_other_list_is_filled() {
        let n = parse("node:\n  rendezvous:\n    nostr:\n      advert_relays: [\"wss://example.org\"]\n")
            .unwrap()
            .node
            .rendezvous
            .nostr;
        assert_eq!(n.advert_relays, vec!["wss://example.org".to_string()]);
        assert_ours(&n.dm_relays);
        let n = parse("node:\n  rendezvous:\n    nostr:\n      dm_relays: []\n").unwrap().node.rendezvous.nostr;
        assert!(n.dm_relays.is_empty(), "an empty list the user wrote stays empty");
        assert_ours(&n.advert_relays);
    }

    #[test]
    fn the_dns_responder_takes_a_free_port_unless_one_is_named() {
        assert_eq!(Config::default().dns.port(), 5354, "the engine's default, or this proves nothing");
        assert_eq!(parse("").unwrap().dns.port(), 0);
        assert_eq!(parse("dns:\n  enabled: true\n").unwrap().dns.port(), 0);
        assert_eq!(parse("dns:\n  port: 5399\n").unwrap().dns.port(), 5399);
        assert!(parse("").unwrap().dns.enabled);
        assert!(!parse("dns:\n  enabled: false\n").unwrap().dns.enabled, "off stays off");
    }

    #[test]
    fn a_non_mapping_level_is_an_error() {
        assert!(parse("node: 3\n").is_err());
        assert!(parse("node:\n  rendezvous: [a]\n").is_err());
    }

    #[test]
    fn user_settings_survive() {
        let c = parse("node:\n  leaf_only: true\ntransports:\n  udp:\n    bind_addr: \"0.0.0.0:2121\"\n").unwrap();
        assert!(c.node.leaf_only);
    }
}
