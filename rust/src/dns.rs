//! `.fips` names inside the packet tunnel.
//!
//! The tunnel tells iOS that names under `fips` are answered by
//! [`RESOLVER`], an address inside `fd00::/8` (`NEDNSSettings`, match domain
//! `fips`). That address is routed into the tunnel, so a `.fips` lookup from
//! Safari or any other app arrives as an IPv6/UDP packet in
//! [`crate::FipsNode::send_packet`]. It is lifted out there and never enters
//! the mesh.
//!
//! The answer comes from the engine's own `.fips` responder, the way upstream
//! means an app-owned TUN to do it (`Node::dns_local_addr`): the DNS payload
//! goes to the responder's loopback socket and the answer is wrapped in a
//! reply packet for the phone. Going through the responder, and not working
//! the address out here, is what teaches the node the name's public key: an
//! `fd…` address is a hash, and without the key the first packet to it gets
//! "no route".
//!
//! What the responder answers: `<npub>.fips` gets its AAAA; any other name,
//! under `fips` or not, gets NXDOMAIN.
//!
//! Nothing here can reach real DNS. A query is only ever sent to the
//! responder on loopback ([`dial_addr`] refuses anything else), and when
//! there is no responder, or it does not answer, the phone gets SERVFAIL.

use std::net::{Ipv6Addr, SocketAddr, UdpSocket};
use std::sync::mpsc::{Receiver, SyncSender, TrySendError, sync_channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::PacketSink;

/// The in-tunnel resolver: the address the tunnel gives iOS as the DNS
/// server for `fips`. It is inside `fd00::/8` so the tunnel's one route
/// carries it, and it is not a node: a mesh address is `fd` plus 15 hash
/// bytes, and no key is known to hash to this.
pub const RESOLVER: Ipv6Addr = Ipv6Addr::new(0xfd00, 0, 0, 0, 0, 0, 0, 0x53);

const DNS_PORT: u16 = 53;
const IPV6_HEADER: usize = 40;
const UDP_HEADER: usize = 8;
const NEXT_HEADER_UDP: u8 = 17;
const DNS_HEADER: usize = 12;

/// How long one query waits for the responder. It is in this process and
/// answers in well under a millisecond; this only bounds a dead one.
const ANSWER_WAIT: Duration = Duration::from_millis(500);
/// Queries waiting for the worker. More than this and the newest is dropped;
/// the phone's resolver asks again.
const QUEUE: usize = 64;
/// The largest answer read from the responder (it sends at most 512 bytes
/// without EDNS; the room is for one that does).
const MAX_ANSWER: usize = 1232;

/// A DNS query the phone sent to [`RESOLVER`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Query {
    /// Who asked: where the answer goes.
    pub from: Ipv6Addr,
    pub from_port: u16,
    /// The DNS message, without IP or UDP headers.
    pub payload: Vec<u8>,
}

/// The query in `packet`, if it is one for the in-tunnel resolver: IPv6, UDP
/// right after the fixed header, from the phone's own tunnel address `own`
/// to [`RESOLVER`] port 53. Anything else is `None` and is the node's to
/// carry or refuse.
pub fn query_of(packet: &[u8], own: Ipv6Addr) -> Option<Query> {
    if packet.len() < IPV6_HEADER + UDP_HEADER || packet[0] >> 4 != 6 || packet[6] != NEXT_HEADER_UDP {
        return None;
    }
    let addr = |at: usize| Ipv6Addr::from(<[u8; 16]>::try_from(&packet[at..at + 16]).unwrap());
    let word = |at: usize| u16::from_be_bytes([packet[at], packet[at + 1]]);
    let (from, to) = (addr(8), addr(24));
    if to != RESOLVER || from != own || word(IPV6_HEADER + 2) != DNS_PORT {
        return None;
    }
    // The UDP length must fit both the IPv6 payload length and the bytes
    // that are really there.
    let udp_len = word(IPV6_HEADER + 4) as usize;
    if udp_len < UDP_HEADER || udp_len > word(4) as usize || IPV6_HEADER + udp_len > packet.len() {
        return None;
    }
    Some(Query {
        from,
        from_port: word(IPV6_HEADER),
        payload: packet[IPV6_HEADER + UDP_HEADER..IPV6_HEADER + udp_len].to_vec(),
    })
}

/// The IPv6/UDP packet that carries the DNS message `payload` from
/// [`RESOLVER`] port 53 back to `to`.
pub fn reply_packet(to: Ipv6Addr, to_port: u16, payload: &[u8]) -> Vec<u8> {
    let udp_len = UDP_HEADER + payload.len();
    let mut p = vec![0u8; IPV6_HEADER + udp_len];
    p[0] = 0x60;
    p[4..6].copy_from_slice(&(udp_len as u16).to_be_bytes());
    p[6] = NEXT_HEADER_UDP;
    p[7] = 64;
    p[8..24].copy_from_slice(&RESOLVER.octets());
    p[24..40].copy_from_slice(&to.octets());
    p[40..42].copy_from_slice(&DNS_PORT.to_be_bytes());
    p[42..44].copy_from_slice(&to_port.to_be_bytes());
    p[44..46].copy_from_slice(&(udp_len as u16).to_be_bytes());
    p[48..].copy_from_slice(payload);
    let sum = udp_checksum(&p);
    p[46..48].copy_from_slice(&sum.to_be_bytes());
    p
}

/// The UDP checksum of an IPv6/UDP packet (RFC 8200 §8.1), computed with
/// the packet's own checksum field read as it stands: zero there gives the
/// value to write, and a packet with a good checksum gives 0xffff.
fn udp_checksum(packet: &[u8]) -> u16 {
    let udp = &packet[IPV6_HEADER..];
    let mut sum: u32 = 0;
    let mut add = |bytes: &[u8]| {
        for pair in bytes.chunks(2) {
            sum += u32::from(u16::from_be_bytes([pair[0], *pair.get(1).unwrap_or(&0)]));
        }
    };
    add(&packet[8..40]);
    add(&(udp.len() as u32).to_be_bytes());
    add(&[0, 0, 0, NEXT_HEADER_UDP]);
    add(udp);
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    // A computed zero goes out as 0xffff: zero means "no checksum", which
    // IPv6 does not allow.
    match !(sum as u16) {
        0 => 0xffff,
        s => s,
    }
}

/// SERVFAIL for `query`: its id, the response bit, its RD bit, and no
/// records or question. `None` when `query` is not a DNS query at all (too
/// short, or itself a response), which gets no answer.
pub fn servfail(query: &[u8]) -> Option<Vec<u8>> {
    if query.len() < DNS_HEADER || query[2] & 0x80 != 0 {
        return None;
    }
    let mut r = vec![0u8; DNS_HEADER];
    r[..2].copy_from_slice(&query[..2]);
    r[2] = 0x80 | (query[2] & 0x01);
    r[3] = 2;
    Some(r)
}

/// Where to reach the engine's responder from this process, or `None` when
/// it is not on loopback: a query is never sent off the phone. A responder
/// bound to the wildcard address is dialled on loopback.
pub fn dial_addr(responder: SocketAddr) -> Option<SocketAddr> {
    let ip = responder.ip();
    if ip.is_loopback() {
        Some(responder)
    } else if ip.is_unspecified() {
        Some(SocketAddr::new(Ipv6Addr::LOCALHOST.into(), responder.port()))
    } else {
        None
    }
}

/// The node's packet callback, shared by the pump and the resolver so the
/// app still gets one packet at a time.
pub(crate) type SharedSink = Arc<Mutex<PacketSink>>;

pub(crate) fn deliver(sink: &SharedSink, packet: &[u8]) {
    (sink.lock().unwrap_or_else(|e| e.into_inner()))(packet);
}

/// The in-tunnel resolver: a worker that asks the engine's responder and
/// hands the answer to the phone. Dropping it stops the worker and waits
/// for it, so no packet callback runs afterwards.
pub(crate) struct Resolver {
    own: Ipv6Addr,
    jobs: Option<SyncSender<Query>>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Resolver {
    /// `responder` is the engine's `.fips` responder (`Node::dns_local_addr`),
    /// `None` when it is off (`dns.enabled: false`) or did not come up. The
    /// resolver runs either way: without a responder every query gets
    /// SERVFAIL, so a `.fips` name fails at once and is asked nowhere else.
    pub(crate) fn start(own: Ipv6Addr, responder: Option<SocketAddr>, sink: SharedSink) -> std::io::Result<Self> {
        let upstream = match responder.and_then(dial_addr) {
            Some(addr) => {
                let bind: SocketAddr = if addr.is_ipv6() { "[::1]:0" } else { "127.0.0.1:0" }.parse().unwrap();
                let sock = UdpSocket::bind(bind)?;
                sock.connect(addr)?;
                sock.set_read_timeout(Some(ANSWER_WAIT))?;
                Some(sock)
            }
            None => {
                if let Some(addr) = responder {
                    tracing::warn!(%addr, ".fips responder is not on loopback; names will not resolve");
                }
                None
            }
        };
        let (jobs, queue) = sync_channel(QUEUE);
        let worker = std::thread::Builder::new()
            .name("fipsnode-dns".into())
            .spawn(move || work(queue, upstream, sink))?;
        Ok(Self { own, jobs: Some(jobs), worker: Some(worker) })
    }

    /// Whether names resolve: the engine's responder is up and reachable.
    pub(crate) fn serving(responder: Option<SocketAddr>) -> bool {
        responder.and_then(dial_addr).is_some()
    }

    /// Take `packet` if it is a query for the resolver. `true` means it was
    /// taken (answered later on the packet callback, or dropped because the
    /// queue is full) and must not go into the mesh.
    pub(crate) fn take(&self, packet: &[u8]) -> bool {
        let Some(query) = query_of(packet, self.own) else {
            return false;
        };
        if let Some(jobs) = &self.jobs
            && let Err(TrySendError::Full(_)) = jobs.try_send(query)
        {
            tracing::debug!(".fips query dropped: the resolver is busy");
        }
        true
    }
}

impl Drop for Resolver {
    fn drop(&mut self) {
        self.jobs.take();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn work(queue: Receiver<Query>, upstream: Option<UdpSocket>, sink: SharedSink) {
    while let Ok(query) = queue.recv() {
        let answer = upstream.as_ref().and_then(|sock| ask(sock, &query.payload)).or_else(|| servfail(&query.payload));
        if let Some(answer) = answer {
            deliver(&sink, &reply_packet(query.from, query.from_port, &answer));
        }
    }
}

/// One question to the responder: its answer, matched by DNS id so a late
/// answer to an earlier query is not handed to this one.
fn ask(sock: &UdpSocket, payload: &[u8]) -> Option<Vec<u8>> {
    if payload.len() < 2 || sock.send(payload).is_err() {
        return None;
    }
    let end = Instant::now() + ANSWER_WAIT;
    let mut buf = [0u8; MAX_ANSWER];
    while Instant::now() < end {
        match sock.recv(&mut buf) {
            Ok(n) if n >= DNS_HEADER && buf[..2] == payload[..2] => return Some(buf[..n].to_vec()),
            Ok(_) => {}
            Err(_) => return None,
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    const OWN: Ipv6Addr = Ipv6Addr::new(0xfd12, 0x3456, 0, 0, 0, 0, 0, 1);

    /// An IPv6/UDP packet with `payload`, as the phone's resolver sends it.
    fn udp(from: Ipv6Addr, to: Ipv6Addr, from_port: u16, to_port: u16, payload: &[u8]) -> Vec<u8> {
        let udp_len = 8 + payload.len();
        let mut p = vec![0u8; 40 + udp_len];
        p[0] = 0x60;
        p[4..6].copy_from_slice(&(udp_len as u16).to_be_bytes());
        p[6] = 17;
        p[7] = 64;
        p[8..24].copy_from_slice(&from.octets());
        p[24..40].copy_from_slice(&to.octets());
        p[40..42].copy_from_slice(&from_port.to_be_bytes());
        p[42..44].copy_from_slice(&to_port.to_be_bytes());
        p[44..46].copy_from_slice(&(udp_len as u16).to_be_bytes());
        p[48..].copy_from_slice(payload);
        p
    }

    const Q: &[u8] = &[0xab, 0xcd, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0, 1, b'x', 4, b'f', b'i', b'p', b's', 0, 0, 28, 0, 1];

    #[test]
    fn the_resolver_address_is_routed_into_the_tunnel() {
        assert_eq!(RESOLVER.octets()[0], 0xfd, "outside fd00::/8 the tunnel's route does not carry it");
        assert_eq!(RESOLVER.to_string(), "fd00::53");
    }

    #[test]
    fn a_query_to_the_resolver_is_lifted_out() {
        let q = query_of(&udp(OWN, RESOLVER, 50123, 53, Q), OWN).expect("a query");
        assert_eq!(q, Query { from: OWN, from_port: 50123, payload: Q.to_vec() });
    }

    #[test]
    fn everything_else_is_left_to_the_node() {
        let other = Ipv6Addr::new(0xfd99, 0, 0, 0, 0, 0, 0, 7);
        assert!(query_of(&udp(OWN, other, 50123, 53, Q), OWN).is_none(), "DNS to a mesh node");
        assert!(query_of(&udp(OWN, RESOLVER, 50123, 5353, Q), OWN).is_none(), "another port");
        assert!(query_of(&udp(other, RESOLVER, 50123, 53, Q), OWN).is_none(), "not from the phone's own address");
        let mut tcp = udp(OWN, RESOLVER, 50123, 53, Q);
        tcp[6] = 6;
        assert!(query_of(&tcp, OWN).is_none(), "TCP");
        let mut v4 = udp(OWN, RESOLVER, 50123, 53, Q);
        v4[0] = 0x45;
        assert!(query_of(&v4, OWN).is_none(), "not IPv6");
        let whole = udp(OWN, RESOLVER, 50123, 53, Q);
        for cut in [0, 39, 47] {
            assert!(query_of(&whole[..cut], OWN).is_none(), "{cut} bytes");
        }
    }

    #[test]
    fn a_udp_length_that_lies_is_refused() {
        let good = udp(OWN, RESOLVER, 50123, 53, Q);
        let mut long = good.clone();
        long[44..46].copy_from_slice(&((8 + Q.len() + 1) as u16).to_be_bytes());
        assert!(query_of(&long, OWN).is_none(), "longer than the packet");
        let mut short = good.clone();
        short[44..46].copy_from_slice(&7u16.to_be_bytes());
        assert!(query_of(&short, OWN).is_none(), "shorter than a UDP header");
        // Trailing bytes after the UDP datagram are not part of the query.
        let mut padded = good.clone();
        padded.extend_from_slice(b"junk");
        assert_eq!(query_of(&padded, OWN).unwrap().payload, Q);
    }

    #[test]
    fn the_reply_goes_back_from_the_resolver_with_a_good_checksum() {
        let answer = b"\xab\xcd\x85\x00some answer";
        let p = reply_packet(OWN, 50123, answer);
        assert_eq!(p[0] >> 4, 6);
        assert_eq!(p[6], 17);
        assert_eq!(u16::from_be_bytes([p[4], p[5]]) as usize, 8 + answer.len());
        assert_eq!(p[8..24], RESOLVER.octets());
        assert_eq!(p[24..40], OWN.octets());
        assert_eq!(u16::from_be_bytes([p[40], p[41]]), 53);
        assert_eq!(u16::from_be_bytes([p[42], p[43]]), 50123);
        assert_eq!(&p[48..], answer);
        assert_ne!(&p[46..48], &[0, 0], "IPv6 UDP must carry a checksum");
        assert_eq!(udp_checksum(&p), 0xffff, "summing a packet with its checksum in place gives all ones");
        let mut bad = p.clone();
        bad[50] ^= 1;
        assert_ne!(udp_checksum(&bad), 0xffff, "or this check proves nothing");
        // An odd-length payload pads with a zero byte.
        assert_eq!(udp_checksum(&reply_packet(OWN, 1, b"odd")), 0xffff);
    }

    #[test]
    fn a_known_checksum() {
        // ::1 -> ::1, ports 1 -> 2, payload "hi": worked by hand.
        // pseudo: 1 + 1 + len 10 + nh 17 = 0x1d; udp: 1 + 2 + 10 + 0x6869 = 0x6876
        let mut p = udp(Ipv6Addr::LOCALHOST, Ipv6Addr::LOCALHOST, 1, 2, b"hi");
        let sum = udp_checksum(&p);
        assert_eq!(sum, !(0x1d + 0x6876u16));
        p[46..48].copy_from_slice(&sum.to_be_bytes());
        assert_eq!(udp_checksum(&p), 0xffff);
    }

    #[test]
    fn servfail_keeps_the_id_and_carries_nothing_else() {
        let r = servfail(Q).unwrap();
        assert_eq!(r, [0xab, 0xcd, 0x81, 0x02, 0, 0, 0, 0, 0, 0, 0, 0]);
        assert!(servfail(&Q[..11]).is_none(), "too short to be DNS");
        assert!(servfail(&r).is_none(), "a response gets no answer");
    }

    #[test]
    fn a_query_is_only_ever_sent_to_loopback() {
        let at = |s: &str| s.parse::<SocketAddr>().unwrap();
        assert_eq!(dial_addr(at("[::1]:5354")), Some(at("[::1]:5354")));
        assert_eq!(dial_addr(at("127.0.0.1:5354")), Some(at("127.0.0.1:5354")));
        assert_eq!(dial_addr(at("[::]:40000")), Some(at("[::1]:40000")));
        assert_eq!(dial_addr(at("0.0.0.0:40000")), Some(at("[::1]:40000")));
        for off_phone in ["1.1.1.1:53", "[2606:4700:4700::1111]:53", "192.168.1.1:53", "[fd00::53]:53"] {
            assert_eq!(dial_addr(at(off_phone)), None, "{off_phone}");
            assert!(!Resolver::serving(Some(at(off_phone))));
        }
        assert!(Resolver::serving(Some(at("[::1]:5354"))));
        assert!(!Resolver::serving(None));
    }

    fn collecting() -> (SharedSink, Receiver<Vec<u8>>) {
        let (tx, rx) = std::sync::mpsc::channel();
        let sink: PacketSink = Box::new(move |p: &[u8]| {
            let _ = tx.send(p.to_vec());
        });
        (Arc::new(Mutex::new(sink)), rx)
    }

    #[test]
    fn with_no_responder_a_query_gets_servfail_and_other_packets_pass() {
        let (sink, rx) = collecting();
        let r = Resolver::start(OWN, None, sink).unwrap();
        assert!(!r.take(&udp(OWN, Ipv6Addr::new(0xfd99, 0, 0, 0, 0, 0, 0, 7), 50123, 53, Q)), "not for the resolver");
        assert!(r.take(&udp(OWN, RESOLVER, 50123, 53, Q)));
        let p = rx.recv_timeout(Duration::from_secs(5)).expect("an answer");
        assert_eq!(&p[48..], servfail(Q).unwrap());
        assert_eq!(p[24..40], OWN.octets());
        assert_eq!(u16::from_be_bytes([p[42], p[43]]), 50123);
    }

    #[test]
    fn the_answer_is_the_responders_matched_by_id() {
        // A stand-in responder on loopback: first a stale answer with
        // another id, then the real one.
        let responder = UdpSocket::bind("[::1]:0").unwrap();
        let addr = responder.local_addr().unwrap();
        let served = std::thread::spawn(move || {
            let mut buf = [0u8; 512];
            let (n, from) = responder.recv_from(&mut buf).unwrap();
            responder.send_to(b"\x00\x01\x81\x80 stale answer", from).unwrap();
            let mut answer = buf[..n].to_vec();
            answer[2] |= 0x80;
            answer.extend_from_slice(b"ANSWER");
            responder.send_to(&answer, from).unwrap();
            buf[..n].to_vec()
        });
        let (sink, rx) = collecting();
        let r = Resolver::start(OWN, Some(addr), sink).unwrap();
        assert!(r.take(&udp(OWN, RESOLVER, 50123, 53, Q)));
        let p = rx.recv_timeout(Duration::from_secs(5)).expect("an answer");
        assert_eq!(served.join().unwrap(), Q, "the responder gets the DNS message alone");
        assert_eq!(&p[48..50], &Q[..2]);
        assert!(p.ends_with(b"ANSWER"), "the stale answer was handed over");
        assert_eq!(udp_checksum(&p), 0xffff);
    }

    #[test]
    fn a_silent_responder_means_servfail_not_a_hang() {
        let silent = UdpSocket::bind("[::1]:0").unwrap();
        let (sink, rx) = collecting();
        let r = Resolver::start(OWN, Some(silent.local_addr().unwrap()), sink).unwrap();
        assert!(r.take(&udp(OWN, RESOLVER, 50123, 53, Q)));
        let p = rx.recv_timeout(Duration::from_secs(5)).expect("an answer");
        assert_eq!(&p[48..], servfail(Q).unwrap());
    }

    #[test]
    fn no_answer_is_delivered_after_the_resolver_is_dropped() {
        let (sink, rx) = collecting();
        let r = Resolver::start(OWN, None, sink).unwrap();
        for _ in 0..10 {
            r.take(&udp(OWN, RESOLVER, 50123, 53, Q));
        }
        drop(r);
        let seen = rx.try_iter().count();
        assert!(seen <= 10);
        std::thread::sleep(Duration::from_millis(50));
        assert_eq!(rx.try_iter().count(), 0, "a callback ran after drop returned");
    }
}

/// Ask the engine's responder for `name` (AAAA) once and wait up to
/// [`ANSWER_WAIT`] for any answer. Asking is what teaches the node the far
/// key; the answer itself is not needed (the address is a function of the
/// npub). Used by [`crate::FipsNode::stream`], which has no phone packet to
/// carry the question.
pub(crate) fn learn(responder: SocketAddr, name: &str) {
    let bind: SocketAddr = if responder.is_ipv6() { "[::1]:0" } else { "127.0.0.1:0" }.parse().unwrap();
    let Ok(sock) = UdpSocket::bind(bind) else { return };
    if sock.connect(responder).is_err() || sock.set_read_timeout(Some(ANSWER_WAIT)).is_err() {
        return;
    }
    let _ = ask(&sock, &aaaa_query(name));
}

/// A recursion-desired AAAA question for `name`, random id.
pub(crate) fn aaaa_query(name: &str) -> Vec<u8> {
    let id = u16::from_str_radix(&crate::stream::random_hex()[..4], 16).unwrap_or(0xf1b5);
    let mut q = Vec::with_capacity(DNS_HEADER + name.len() + 6);
    q.extend_from_slice(&id.to_be_bytes());
    q.extend_from_slice(&[0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
    for label in name.trim_end_matches('.').split('.') {
        q.push(label.len().min(63) as u8);
        q.extend_from_slice(&label.as_bytes()[..label.len().min(63)]);
    }
    q.extend_from_slice(&[0, 0, 28, 0, 1]);
    q
}
