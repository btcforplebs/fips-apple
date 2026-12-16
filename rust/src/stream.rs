//! `stream`: a one-use 127.0.0.1 port on this node, spliced to `[npub]:port`
//! over the mesh. It is how an app on the phone reaches a far TCP service
//! (FIPS VNC → a Mac's :5900) through FIPS Node without dialing an fd address
//! through the kernel, so the route can't be bent off-mesh by a LAN or VPN.
//!
//! Upstream's model, unchanged: the far side binds a fixed port and checks the
//! caller's authenticated npub itself. This adds only the local hop:
//!
//! - **Strict token.** The first line on the port must be the stream's
//!   128-bit token. A wrong or missing token closes *that* connection and the
//!   port keeps waiting (up to [`TRIES`] bad tries, [`WAIT`] in all), so a
//!   local app racing to the port eats nothing. The right token gets the
//!   stream's proof line back, then the splice.
//! - **Userspace TCP.** The tunnel provider's own sockets bypass its tunnel,
//!   so the node ends the mesh TCP itself (smoltcp). Its local ports come from
//!   [`PORTS`], below the kernel's ephemeral range (49152+), and only packets
//!   for a port it holds are taken from the pump, so the phone's own TCP flows
//!   through the tunnel are never touched.
//!
//! Lean copy of the stream half of tom/named-services `svc/stack.rs` (itself
//! after FIPS VNC's core/src/stack.rs), without the registry.

use smoltcp::iface::{Config, Interface, SocketHandle, SocketSet};
use smoltcp::phy::{Device, DeviceCapabilities, Medium, RxToken, TxToken};
use smoltcp::socket::tcp;
use smoltcp::time::Instant;
use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr};
use std::collections::{HashSet, VecDeque};
use std::io::{ErrorKind, Read, Write};
use std::net::{Ipv6Addr, TcpListener, TcpStream};
use std::ops::Range;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Hands one packet to the mesh. `false` means the mesh queue is full and
/// the packet was not taken: the engine keeps it and tries again, and sends
/// nothing new until it has gone (no sleeping, no dropping).
pub type ToMesh = Arc<dyn Fn(&[u8]) -> bool + Send + Sync>;

/// smoltcp's local ports: below Darwin's ephemeral range (49152-65535).
pub const PORTS: Range<u16> = 40000..49000;
/// How long a stream port waits for the right token.
pub const WAIT: Duration = Duration::from_secs(10);
/// Wrong or missing tokens a stream port takes before it closes.
pub const TRIES: u32 = 8;
/// How long one connection on a stream port has to send its token line.
const TOKEN_WAIT: Duration = Duration::from_secs(2);
const TOKEN_HEX: usize = 32;
/// Open streams at once; more is refused (NE memory: RX_BUF + TX_BUF each).
pub const MAX_OPEN: usize = 8;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
const KEEP_ALIVE: Duration = Duration::from_secs(20);
const IDLE_TIMEOUT: Duration = Duration::from_secs(90);
/// The receive buffer is the window the far side may have in flight: one
/// stream carries at most this much per mesh round trip (256 KB is ~8.5 MB/s
/// at 30 ms). smoltcp scales the window past 64 KB on its own. Sends stay at
/// 64 KB in flight: more only queues up ahead of other streams' packets.
const RX_BUF: usize = 256 * 1024;
const TX_BUF: usize = 64 * 1024;
/// Packets held back while the mesh queue is full; past this (only ACKs
/// can add to it then) a packet is dropped and TCP resends it.
const BACKLOG: usize = 256;
/// Longest sleep with streams open or waiting (deadline checks), and with
/// packets held back for a full mesh queue.
const OPEN_WAIT: Duration = Duration::from_millis(100);
const BACKLOG_WAIT: Duration = Duration::from_millis(1);

/// 128 random bits, hex.
pub fn random_hex() -> String {
    let mut b = [0u8; 16];
    // SAFETY: arc4random_buf fills exactly `len` bytes.
    unsafe { arc4random_buf(b.as_mut_ptr().cast(), b.len()) };
    b.iter().map(|x| format!("{x:02x}")).collect()
}
unsafe extern "C" {
    fn arc4random_buf(buf: *mut std::ffi::c_void, nbytes: usize);
}

/// What the bridge hands the app.
#[derive(Debug, Clone)]
pub struct Offer {
    pub port: u16,
    pub token: String,
    pub proof: String,
}

#[derive(Default)]
pub struct Counters {
    pub opened: AtomicU64,
    pub bad_tokens: AtomicU64,
    pub open: AtomicU64,
    pub waiting: AtomicU64,
    pub rx: AtomicU64,
    pub tx: AtomicU64,
}

struct Ask {
    listener: TcpListener,
    peer: Ipv6Addr,
    port: u16,
    token: String,
    proof: String,
}

/// The stream engine beside one node. Cheap when idle: one thread asleep in
/// `poll(2)` on its loopback sockets and a wake socket, so it runs the moment
/// an app writes, a full local socket drains, or a mesh packet arrives.
pub struct Streams {
    asks: Mutex<Vec<Ask>>,
    /// smoltcp local ports in use: the pump hands their packets here.
    held: Arc<Mutex<HashSet<u16>>>,
    from_mesh: Mutex<Sender<Vec<u8>>>,
    /// One byte here wakes the engine; `armed` keeps it to one per sleep.
    wake: UnixStream,
    /// A second handle on the engine's read end, so it stays open while
    /// `Streams` lives: a `wake()` after the thread ended (from `take()`
    /// racing `stop()`) must not write to a closed peer (SIGPIPE).
    _woken: UnixStream,
    armed: AtomicBool,
    own: Ipv6Addr,
    stop: Arc<AtomicBool>,
    pub counters: Arc<Counters>,
    thread: Mutex<Option<std::thread::JoinHandle<()>>>,
}

impl Streams {
    pub fn start(own: Ipv6Addr, mtu: usize, to_mesh: ToMesh) -> std::io::Result<Arc<Self>> {
        let (tx, rx) = channel();
        let (wake, woken) = UnixStream::pair()?;
        wake.set_nonblocking(true)?;
        woken.set_nonblocking(true)?;
        let s = Arc::new(Self {
            asks: Mutex::new(Vec::new()),
            held: Arc::new(Mutex::new(HashSet::new())),
            from_mesh: Mutex::new(tx),
            wake,
            _woken: woken.try_clone()?,
            armed: AtomicBool::new(false),
            own,
            stop: Arc::new(AtomicBool::new(false)),
            counters: Arc::new(Counters::default()),
            thread: Mutex::new(None),
        });
        let t = {
            let s = s.clone();
            std::thread::Builder::new().name("fipsnode-stream".into()).spawn(move || run(&s, mtu, to_mesh, rx, woken))?
        };
        *s.thread.lock().unwrap_or_else(|e| e.into_inner()) = Some(t);
        Ok(s)
    }

    /// A new one-use port for `[peer]:port`.
    pub fn offer(&self, peer: Ipv6Addr, port: u16) -> std::io::Result<Offer> {
        if peer == self.own || !is_mesh(peer) {
            return Err(std::io::Error::new(ErrorKind::InvalidInput, "not a far mesh address"));
        }
        if self.counters.open.load(Ordering::Relaxed) + self.counters.waiting.load(Ordering::Relaxed) >= MAX_OPEN as u64 {
            return Err(std::io::Error::new(ErrorKind::WouldBlock, "too many open streams"));
        }
        let listener = TcpListener::bind("127.0.0.1:0")?;
        listener.set_nonblocking(true)?;
        let offer = Offer { port: listener.local_addr()?.port(), token: random_hex(), proof: random_hex() };
        self.asks.lock().unwrap_or_else(|e| e.into_inner()).push(Ask {
            listener,
            peer,
            port,
            token: offer.token.clone(),
            proof: offer.proof.clone(),
        });
        self.counters.waiting.fetch_add(1, Ordering::Relaxed);
        self.wake();
        Ok(offer)
    }

    /// Take `pkt` (from the mesh, already through the inbound filter) if it
    /// is TCP to this node on a port the stream engine holds.
    pub fn take(&self, pkt: &[u8]) -> bool {
        let Some(port) = tcp_dst_port(pkt, self.own) else { return false };
        if !PORTS.contains(&port) || !self.held.lock().unwrap_or_else(|e| e.into_inner()).contains(&port) {
            return false;
        }
        let _ = self.from_mesh.lock().unwrap_or_else(|e| e.into_inner()).send(pkt.to_vec());
        self.wake();
        true
    }

    /// Wake the engine thread. Only the first call after it went to sleep
    /// writes; a full wake socket already means "awake".
    fn wake(&self) {
        if !self.armed.swap(true, Ordering::SeqCst) {
            let _ = (&self.wake).write(&[1]);
        }
    }

    pub fn stop(&self) {
        self.stop.store(true, Ordering::SeqCst);
        let _ = self.from_mesh.lock().unwrap_or_else(|e| e.into_inner()).send(Vec::new());
        self.wake();
        if let Some(t) = self.thread.lock().unwrap_or_else(|e| e.into_inner()).take() {
            let _ = t.join();
        }
    }
}

fn is_mesh(a: Ipv6Addr) -> bool {
    a.octets()[0] == 0xfd
}

/// The TCP destination port of an IPv6 packet to `own` with no extension
/// headers (the engine never sends any), else `None`.
pub fn tcp_dst_port(pkt: &[u8], own: Ipv6Addr) -> Option<u16> {
    if pkt.len() < 60 || pkt[0] >> 4 != 6 || pkt[6] != 6 || pkt[24..40] != own.octets() {
        return None;
    }
    Some(u16::from_be_bytes([pkt[42], pkt[43]]))
}

struct Dev {
    to_mesh: ToMesh,
    from_mesh: Receiver<Vec<u8>>,
    mtu: usize,
    rx: VecDeque<Vec<u8>>,
    /// Packets the full mesh queue did not take yet, oldest first.
    backlog: VecDeque<Vec<u8>>,
}
impl Dev {
    /// Hand held-back packets to the mesh, oldest first, until it is full.
    fn flush(&mut self) {
        while let Some(p) = self.backlog.front() {
            if !(self.to_mesh)(p) {
                return;
            }
            self.backlog.pop_front();
        }
    }
}
struct Rx(Vec<u8>);
struct Tx<'a> {
    to_mesh: &'a ToMesh,
    backlog: &'a mut VecDeque<Vec<u8>>,
}
impl RxToken for Rx {
    fn consume<R, F: FnOnce(&[u8]) -> R>(self, f: F) -> R {
        f(&self.0)
    }
}
impl TxToken for Tx<'_> {
    fn consume<R, F: FnOnce(&mut [u8]) -> R>(self, len: usize, f: F) -> R {
        let mut buf = vec![0u8; len];
        let r = f(&mut buf);
        // Behind held-back packets, or into a full queue: hold it (order kept).
        if (!self.backlog.is_empty() || !(self.to_mesh)(&buf)) && self.backlog.len() < BACKLOG {
            self.backlog.push_back(buf);
        }
        r
    }
}
impl Device for Dev {
    type RxToken<'a> = Rx;
    type TxToken<'a> = Tx<'a>;
    fn receive(&mut self, _: Instant) -> Option<(Rx, Tx<'_>)> {
        while let Ok(p) = self.from_mesh.try_recv() {
            if !p.is_empty() {
                self.rx.push_back(p);
            }
        }
        let p = self.rx.pop_front()?;
        Some((Rx(p), Tx { to_mesh: &self.to_mesh, backlog: &mut self.backlog }))
    }
    fn transmit(&mut self, _: Instant) -> Option<Tx<'_>> {
        // While the mesh queue is full, new data waits in the socket buffers.
        if !self.backlog.is_empty() {
            return None;
        }
        Some(Tx { to_mesh: &self.to_mesh, backlog: &mut self.backlog })
    }
    fn capabilities(&self) -> DeviceCapabilities {
        let mut c = DeviceCapabilities::default();
        c.medium = Medium::Ip;
        c.max_transmission_unit = self.mtu;
        c
    }
}

/// A stream port waiting for its token.
struct Waiting {
    ask: Ask,
    local: u16,
    until: std::time::Instant,
    tries: u32,
    /// Connections that have not sent a full line yet.
    hand: Vec<(TcpStream, Vec<u8>, std::time::Instant)>,
}

struct Splice {
    handle: SocketHandle,
    lport: u16,
    local: TcpStream,
    pending: Vec<u8>,
    local_eof: bool,
    local_shut: bool,
    connected: bool,
    label: String,
}

fn socket() -> tcp::Socket<'static> {
    let mut s = tcp::Socket::new(tcp::SocketBuffer::new(vec![0; RX_BUF]), tcp::SocketBuffer::new(vec![0; TX_BUF]));
    // With a 256 KB window, no full-window bursts into the mesh queue.
    s.set_congestion_control(tcp::CongestionControl::Reno);
    s.set_nagle_enabled(false);
    s.set_keep_alive(Some(KEEP_ALIVE.into()));
    s.set_timeout(Some(CONNECT_TIMEOUT.into()));
    s
}

/// Constant-time compare for the token.
fn same(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// One token line check: `Some(true)` won, `Some(false)` refused, `None` not yet.
fn token_verdict(line: &[u8], token: &str, late: bool) -> Option<bool> {
    match line.iter().position(|b| *b == b'\n') {
        Some(nl) => Some(nl + 1 == line.len() && same(&line[..nl], token.as_bytes())),
        None if line.len() > TOKEN_HEX + 2 || late => Some(false),
        None => None,
    }
}

fn note(s: String) {
    tracing::info!("stream: {s}");
}

#[repr(C)]
struct PollFd {
    fd: RawFd,
    events: i16,
    revents: i16,
}
const POLLIN: i16 = 0x1;
const POLLOUT: i16 = 0x4;
unsafe extern "C" {
    fn poll(fds: *mut PollFd, nfds: u32, timeout: i32) -> i32;
}

/// Sleep until one of `fds` is ready or `wait` runs out.
fn sleep_on(fds: &mut [PollFd], wait: Duration) {
    // Round up: a 0.4 ms smoltcp timer must not spin as a 0 ms timeout.
    let ms = wait.as_micros().div_ceil(1000).min(i32::MAX as u128) as i32;
    // SAFETY: `fds` is a live, correctly laid out pollfd array of its length.
    unsafe { poll(fds.as_mut_ptr(), fds.len() as u32, ms) };
}

fn run(me: &Streams, mtu: usize, to_mesh: ToMesh, from_mesh: Receiver<Vec<u8>>, mut woken: UnixStream) {
    let mut dev = Dev { to_mesh, from_mesh, mtu, rx: VecDeque::new(), backlog: VecDeque::new() };
    let mut iface = Interface::new(Config::new(HardwareAddress::Ip), &mut dev, Instant::now());
    iface.update_ip_addrs(|a| {
        let _ = a.push(IpCidr::new(IpAddress::Ipv6(me.own), 8));
    });
    let mut sockets = SocketSet::new(vec![]);
    let mut waiting: Vec<Waiting> = Vec::new();
    let mut splices: Vec<Splice> = Vec::new();
    let mut next = PORTS.start;
    let c = &me.counters;
    let mut buf = vec![0u8; RX_BUF];
    let mut fds: Vec<PollFd> = Vec::new();

    while !me.stop.load(Ordering::SeqCst) {
        // Re-arm the wake before reading anything, so a packet or ask that
        // lands after this point always writes a fresh wake byte.
        let mut drain = [0u8; 64];
        while matches!(woken.read(&mut drain), Ok(n) if n > 0) {}
        me.armed.swap(false, Ordering::SeqCst);
        let now = std::time::Instant::now();
        for ask in me.asks.lock().unwrap_or_else(|e| e.into_inner()).drain(..) {
            let local = ask.listener.local_addr().map(|a| a.port()).unwrap_or(0);
            waiting.push(Waiting { ask, local, until: now + WAIT, tries: 0, hand: Vec::new() });
        }

        dev.flush();
        iface.poll(Instant::now(), &mut dev, &mut sockets);
        let mut busy = false;

        // Local -> mesh: strict token, then the splice.
        waiting.retain_mut(|w| {
            let mut bad = 0u32;
            loop {
                match w.ask.listener.accept() {
                    Ok((stream, from)) => {
                        busy = true;
                        if w.hand.len() >= TRIES as usize {
                            // At most TRIES connections in hand: an extra one is closed
                            // at once and counts as a bad try.
                            bad += 1;
                            let _ = stream.shutdown(std::net::Shutdown::Both);
                        } else if from.ip().is_loopback() && stream.set_nonblocking(true).is_ok() {
                            w.hand.push((stream, Vec::new(), now + TOKEN_WAIT));
                        }
                    }
                    Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                    Err(_) => {
                        c.waiting.fetch_sub(1, Ordering::Relaxed);
                        return false;
                    }
                }
            }
            let mut won: Option<TcpStream> = None;
            w.hand.retain_mut(|(stream, line, until)| {
                if won.is_some() {
                    return true;
                }
                let mut b = [0u8; 64];
                loop {
                    match stream.read(&mut b) {
                        Ok(0) => {
                            bad += 1;
                            return false;
                        }
                        Ok(n) => line.extend_from_slice(&b[..n]),
                        Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                        Err(_) => {
                            bad += 1;
                            return false;
                        }
                    }
                    if line.len() > TOKEN_HEX + 2 {
                        break;
                    }
                }
                match token_verdict(line, &w.ask.token, now >= *until) {
                    Some(true) => {
                        won = stream.try_clone().ok();
                        false
                    }
                    Some(false) => {
                        bad += 1;
                        let _ = stream.shutdown(std::net::Shutdown::Both);
                        false
                    }
                    None => true,
                }
            });
            if bad > 0 {
                w.tries += bad;
                c.bad_tokens.fetch_add(bad as u64, Ordering::Relaxed);
                note(format!(":{} closed {bad} connection(s) without its token", w.local));
            }
            if let Some(mut stream) = won {
                c.waiting.fetch_sub(1, Ordering::Relaxed);
                for (s, _, _) in &w.hand {
                    let _ = s.shutdown(std::net::Shutdown::Both);
                }
                let _ = stream.set_nodelay(true);
                // The proof goes first; the app sends nothing more until it has checked it.
                if stream.write_all(format!("{}\n", w.ask.proof).as_bytes()).is_err() {
                    return false;
                }
                let held = me.held.lock().unwrap_or_else(|e| e.into_inner());
                let mut lport = None;
                for _ in 0..PORTS.len() {
                    next = if next + 1 >= PORTS.end { PORTS.start } else { next + 1 };
                    if !held.contains(&next) {
                        lport = Some(next);
                        break;
                    }
                }
                drop(held);
                let Some(lport) = lport else { return false };
                let mut s = socket();
                let label = format!("[{}]:{}", w.ask.peer, w.ask.port);
                if let Err(e) = s.connect(iface.context(), (IpAddress::Ipv6(w.ask.peer), w.ask.port), lport) {
                    note(format!("mesh connect {label}: {e}"));
                    return false;
                }
                me.held.lock().unwrap_or_else(|e| e.into_inner()).insert(lport);
                c.opened.fetch_add(1, Ordering::Relaxed);
                note(format!("token ok on :{}, connecting {label}", w.local));
                splices.push(Splice { handle: sockets.add(s), lport, local: stream, pending: Vec::new(), local_eof: false, local_shut: false, connected: false, label });
                return false;
            }
            if w.tries >= TRIES || now >= w.until {
                c.waiting.fetch_sub(1, Ordering::Relaxed);
                note(format!(":{} closed unused ({} bad tries)", w.local, w.tries));
                return false;
            }
            true
        });

        splices.retain_mut(|sp| {
            let s = sockets.get_mut::<tcp::Socket>(sp.handle);
            if !sp.connected && s.may_send() {
                sp.connected = true;
                s.set_timeout(Some(IDLE_TIMEOUT.into()));
                note(format!("connected {}", sp.label));
            }
            if sp.pending.is_empty() && s.can_recv() {
                if let Ok(n) = s.recv_slice(&mut buf) {
                    sp.pending.extend_from_slice(&buf[..n]);
                    c.rx.fetch_add(n as u64, Ordering::Relaxed);
                    busy |= n > 0;
                }
            }
            if !sp.pending.is_empty() {
                match sp.local.write(&sp.pending) {
                    Ok(n) => {
                        sp.pending.drain(..n);
                        busy = true;
                    }
                    Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                    Err(_) => {
                        sp.pending.clear();
                        s.abort();
                    }
                }
            }
            if !sp.local_eof && s.may_send() && s.send_capacity() > s.send_queue() {
                let room = (s.send_capacity() - s.send_queue()).min(buf.len());
                match sp.local.read(&mut buf[..room]) {
                    Ok(0) => {
                        sp.local_eof = true;
                        s.close();
                    }
                    Ok(n) => {
                        let _ = s.send_slice(&buf[..n]);
                        c.tx.fetch_add(n as u64, Ordering::Relaxed);
                        busy = true;
                    }
                    Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                    Err(_) => {
                        sp.local_eof = true;
                        s.abort();
                    }
                }
            }
            let mesh_fin = matches!(s.state(), tcp::State::CloseWait | tcp::State::LastAck | tcp::State::Closing | tcp::State::TimeWait);
            if mesh_fin && !s.can_recv() && sp.pending.is_empty() && !sp.local_shut {
                sp.local_shut = true;
                let _ = sp.local.shutdown(std::net::Shutdown::Write);
            }
            let done = matches!(s.state(), tcp::State::Closed | tcp::State::TimeWait) && !s.can_recv() && sp.pending.is_empty();
            if done {
                let _ = sp.local.shutdown(std::net::Shutdown::Both);
                note(format!("closed {}{}", sp.label, if sp.connected { "" } else { " (never connected: no route, refused, or timed out)" }));
                sockets.remove(sp.handle);
                me.held.lock().unwrap_or_else(|e| e.into_inner()).remove(&sp.lport);
            }
            !done
        });
        c.open.store(splices.len() as u64, Ordering::Relaxed);

        if !busy {
            // Sleep until a local socket can move bytes, a mesh packet or ask
            // wakes us, or a smoltcp timer or token deadline is due.
            let mut wait = iface
                .poll_delay(Instant::now(), &sockets)
                .map(|d| Duration::from_micros(d.total_micros()))
                .unwrap_or(Duration::from_millis(250))
                .min(if waiting.is_empty() && splices.is_empty() { Duration::from_millis(250) } else { OPEN_WAIT });
            if !dev.backlog.is_empty() {
                // smoltcp may call itself due now (it can't send): retry on a short timer.
                wait = BACKLOG_WAIT;
            }
            fds.clear();
            fds.push(PollFd { fd: woken.as_raw_fd(), events: POLLIN, revents: 0 });
            for w in &waiting {
                wait = wait.min(w.until.saturating_duration_since(now));
                fds.push(PollFd { fd: w.ask.listener.as_raw_fd(), events: POLLIN, revents: 0 });
                for (stream, _, until) in &w.hand {
                    wait = wait.min(until.saturating_duration_since(now));
                    fds.push(PollFd { fd: stream.as_raw_fd(), events: POLLIN, revents: 0 });
                }
            }
            for sp in &splices {
                let s = sockets.get::<tcp::Socket>(sp.handle);
                let mut events = 0;
                // App bytes only when smoltcp has room for them (else the
                // mesh's ACK, a wake, frees the room).
                if !sp.local_eof && s.may_send() && s.send_capacity() > s.send_queue() {
                    events |= POLLIN;
                }
                if !sp.pending.is_empty() {
                    events |= POLLOUT;
                }
                if events != 0 {
                    fds.push(PollFd { fd: sp.local.as_raw_fd(), events, revents: 0 });
                }
            }
            sleep_on(&mut fds, wait);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::Receiver;

    const OWN: Ipv6Addr = Ipv6Addr::new(0xfd11, 0, 0, 0, 0, 0, 0, 1);
    const FAR: Ipv6Addr = Ipv6Addr::new(0xfd22, 0, 0, 0, 0, 0, 0, 2);

    fn tcp(src: Ipv6Addr, dst: Ipv6Addr, sport: u16, dport: u16) -> Vec<u8> {
        let mut p = vec![0u8; 60];
        p[0] = 0x60;
        p[4..6].copy_from_slice(&20u16.to_be_bytes());
        p[6] = 6;
        p[8..24].copy_from_slice(&src.octets());
        p[24..40].copy_from_slice(&dst.octets());
        p[40..42].copy_from_slice(&sport.to_be_bytes());
        p[42..44].copy_from_slice(&dport.to_be_bytes());
        p[52] = 5 << 4;
        p
    }

    fn engine() -> (Arc<Streams>, Receiver<Vec<u8>>) {
        let (tx, rx) = channel::<Vec<u8>>();
        let tx = Mutex::new(tx);
        let s = Streams::start(OWN, 1280, Arc::new(move |p: &[u8]| {
            let _ = tx.lock().unwrap().send(p.to_vec());
            true
        }))
        .unwrap();
        (s, rx)
    }

    fn until(what: &str, f: impl Fn() -> bool) {
        let end = std::time::Instant::now() + Duration::from_secs(5);
        while !f() {
            assert!(std::time::Instant::now() < end, "timed out: {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn line(s: &mut TcpStream) -> Option<String> {
        s.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let mut out = Vec::new();
        let mut b = [0u8; 1];
        loop {
            match s.read(&mut b) {
                Ok(1) if b[0] == b'\n' => return String::from_utf8(out).ok(),
                Ok(1) => out.push(b[0]),
                _ => return None,
            }
        }
    }

    #[test]
    fn token_rules() {
        let t = "a".repeat(32);
        assert_eq!(token_verdict(format!("{t}\n").as_bytes(), &t, false), Some(true));
        assert_eq!(token_verdict(format!("{t}\nRFB").as_bytes(), &t, false), Some(false), "nothing may ride with the token");
        assert_eq!(token_verdict(b"bbbb\n", &t, false), Some(false));
        assert_eq!(token_verdict(t[..10].as_bytes(), &t, false), None, "still typing");
        assert_eq!(token_verdict(t[..10].as_bytes(), &t, true), Some(false), "too slow");
        assert_eq!(token_verdict(&[b'a'; 40], &t, false), Some(false), "too long, no newline");
    }

    #[test]
    fn only_tcp_to_own_on_a_held_port_is_taken() {
        let (s, _rx) = engine();
        s.held.lock().unwrap().insert(40001);
        assert!(s.take(&tcp(FAR, OWN, 5900, 40001)));
        assert!(!s.take(&tcp(FAR, OWN, 5900, 40002)), "not held");
        assert!(!s.take(&tcp(FAR, OWN, 5900, 50000)), "kernel ephemeral range: the phone's own flow");
        assert!(!s.take(&tcp(FAR, FAR, 5900, 40001)), "not to this node");
        let mut udp = tcp(FAR, OWN, 5900, 40001);
        udp[6] = 17;
        assert!(!s.take(&udp));
        s.stop();
    }

    #[test]
    fn offers_refuse_own_and_non_mesh_addresses() {
        let (s, _rx) = engine();
        assert!(s.offer(OWN, 5900).is_err());
        assert!(s.offer("2001:db8::1".parse().unwrap(), 5900).is_err());
        assert!(s.offer(FAR, 5900).is_ok());
        s.stop();
    }

    #[test]
    fn a_stranger_without_the_token_eats_nothing_and_the_right_token_gets_a_syn() {
        let (s, rx) = engine();
        let o = s.offer(FAR, 5900).unwrap();
        // A local app races in first: a wrong token, then none at all.
        let mut wrong = TcpStream::connect(("127.0.0.1", o.port)).unwrap();
        wrong.write_all(b"00000000000000000000000000000000\n").unwrap();
        assert_eq!(line(&mut wrong), None, "the wrong token got the proof");
        let quiet = TcpStream::connect(("127.0.0.1", o.port)).unwrap();
        drop(quiet);
        until("two strangers closed", || s.counters.bad_tokens.load(Ordering::Relaxed) == 2);
        assert!(rx.try_recv().is_err(), "a stranger made the node send to the mesh");
        // The real app still gets its stream.
        let mut app = TcpStream::connect(("127.0.0.1", o.port)).unwrap();
        app.write_all(format!("{}\n", o.token).as_bytes()).unwrap();
        assert_eq!(line(&mut app).as_deref(), Some(o.proof.as_str()));
        let syn = rx.recv_timeout(Duration::from_secs(3)).expect("SYN into the mesh");
        assert_eq!(&syn[8..24], &OWN.octets(), "from this node's own address");
        assert_eq!(&syn[24..40], &FAR.octets());
        assert_eq!(u16::from_be_bytes([syn[42], syn[43]]), 5900);
        let lport = u16::from_be_bytes([syn[40], syn[41]]);
        assert!(PORTS.contains(&lport), "local port {lport} outside the stream range");
        assert!(s.held.lock().unwrap().contains(&lport));
        s.stop();
    }

    #[test]
    fn connections_past_tries_in_hand_close_at_once_as_bad_tries() {
        let (s, _rx) = engine();
        let o = s.offer(FAR, 5900).unwrap();
        // TRIES silent connections fill the hand (none sends a token yet).
        let held: Vec<TcpStream> = (0..TRIES).map(|_| TcpStream::connect(("127.0.0.1", o.port)).unwrap()).collect();
        std::thread::sleep(Duration::from_millis(200)); // let the engine accept them all
        let start = std::time::Instant::now();
        let mut extra = TcpStream::connect(("127.0.0.1", o.port)).unwrap();
        until("extra counted bad", || s.counters.bad_tokens.load(Ordering::Relaxed) >= 1);
        // Well before the held ones' TOKEN_WAIT runs out: only the extra is counted.
        assert!(start.elapsed() < TOKEN_WAIT / 4, "extra waited for the token timeout instead of closing at once");
        assert_eq!(s.counters.bad_tokens.load(Ordering::Relaxed), 1);
        assert_eq!(line(&mut extra), None, "extra connection closed");
        drop(held);
        s.stop();
    }

    #[test]
    fn a_full_mesh_queue_holds_packets_back_without_stalling_or_dropping() {
        let (tx, rx) = channel::<Vec<u8>>();
        let tx = Mutex::new(tx);
        let full = Arc::new(AtomicBool::new(true));
        let refused = Arc::new(AtomicU64::new(0));
        let s = {
            let (full, refused) = (full.clone(), refused.clone());
            Streams::start(OWN, 1280, Arc::new(move |p: &[u8]| {
                if full.load(Ordering::SeqCst) {
                    refused.fetch_add(1, Ordering::SeqCst);
                    return false;
                }
                let _ = tx.lock().unwrap().send(p.to_vec());
                true
            }))
            .unwrap()
        };
        let o = s.offer(FAR, 5900).unwrap();
        let mut app = TcpStream::connect(("127.0.0.1", o.port)).unwrap();
        app.write_all(format!("{}\n", o.token).as_bytes()).unwrap();
        // The engine answers the app at once although the mesh takes nothing.
        let start = std::time::Instant::now();
        assert_eq!(line(&mut app).as_deref(), Some(o.proof.as_str()));
        until("SYN refused by the full queue", || refused.load(Ordering::SeqCst) >= 1);
        assert!(start.elapsed() < Duration::from_millis(500), "the full queue stalled the engine");
        assert!(rx.try_recv().is_err());
        // Room again: the held SYN goes on the short retry, not smoltcp's 1 s resend.
        full.store(false, Ordering::SeqCst);
        let opened = std::time::Instant::now();
        let syn = rx.recv_timeout(Duration::from_secs(3)).expect("held SYN sent");
        assert!(opened.elapsed() < Duration::from_millis(500), "SYN waited {:?}", opened.elapsed());
        assert_eq!(u16::from_be_bytes([syn[42], syn[43]]), 5900);
        s.stop();
    }

    #[test]
    fn a_wake_after_the_engine_thread_ended_never_meets_a_closed_peer() {
        let (s, _rx) = engine();
        s.stop();
        // `stop()` landing just before the thread re-armed leaves `armed`
        // false; a pump `take()` then writes. A closed peer there is SIGPIPE
        // in a host that does not ignore it (Rust's test runtime does, so it
        // shows here as BrokenPipe).
        s.armed.store(false, Ordering::SeqCst);
        match (&s.wake).write(&[1]) {
            Ok(_) => {}
            Err(e) => assert_eq!(e.kind(), ErrorKind::WouldBlock, "wake write after stop: {e}"),
        }
    }

    #[test]
    fn the_port_closes_after_too_many_bad_tries() {
        let (s, _rx) = engine();
        let o = s.offer(FAR, 5900).unwrap();
        for _ in 0..TRIES {
            if let Ok(mut c) = TcpStream::connect(("127.0.0.1", o.port)) {
                let _ = c.write_all(b"nope\n");
                let _ = line(&mut c);
            }
        }
        until("port closed", || TcpStream::connect(("127.0.0.1", o.port)).is_err());
        assert_eq!(s.counters.waiting.load(Ordering::Relaxed), 0);
        s.stop();
    }
}
