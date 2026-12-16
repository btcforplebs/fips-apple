//! Loopback harness for the `stream` engine (src/stream.rs): the far node is
//! a second smoltcp stack at `fd22::2` behind a modelled mesh link (one-way
//! delay, bandwidth, a bounded queue like the node's `tun_channel`), wired
//! straight to `Streams::take`. No VPN, no device, no network.
//!
//!   cargo test --release --test stream_perf -- --ignored --nocapture --test-threads=1

use fipsnode::stream::{Streams, ToMesh};
use smoltcp::iface::{Config, Interface, SocketHandle, SocketSet};
use smoltcp::phy::{Device, DeviceCapabilities, Medium, RxToken, TxToken};
use smoltcp::socket::tcp;
use smoltcp::time::Instant as SInstant;
use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr};
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::net::{Ipv6Addr, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, SyncSender, TrySendError, sync_channel};
use std::sync::Arc;
use std::time::{Duration, Instant};

const OWN: Ipv6Addr = Ipv6Addr::new(0xfd11, 0, 0, 0, 0, 0, 0, 1);
const FAR: Ipv6Addr = Ipv6Addr::new(0xfd22, 0, 0, 0, 0, 0, 0, 2);
const ECHO: u16 = 5900;
const SINK: u16 = 5901;
const SOURCE: u16 = 5902;

#[derive(Clone, Copy)]
struct Link {
    one_way: Duration,
    /// Bytes per second engine -> far; 0 = unlimited.
    bw: u64,
    /// Mesh queue depth (packets) the engine's sends go into.
    queue: usize,
}
const FAST: Link = Link { one_way: Duration::ZERO, bw: 0, queue: 1024 };

/// The engine's send hook, the way src/lib.rs builds it over the node's
/// bounded mesh queue.
fn mesh_out(q: SyncSender<Vec<u8>>) -> ToMesh {
    Arc::new(move |p: &[u8]| !matches!(q.try_send(p.to_vec()), Err(TrySendError::Full(_))))
}

struct FarDev {
    rx: VecDeque<Vec<u8>>,
    out: Vec<Vec<u8>>,
}
struct FRx(Vec<u8>);
struct FTx<'a>(&'a mut Vec<Vec<u8>>);
impl RxToken for FRx {
    fn consume<R, F: FnOnce(&[u8]) -> R>(self, f: F) -> R {
        f(&self.0)
    }
}
impl TxToken for FTx<'_> {
    fn consume<R, F: FnOnce(&mut [u8]) -> R>(self, len: usize, f: F) -> R {
        let mut b = vec![0u8; len];
        let r = f(&mut b);
        self.0.push(b);
        r
    }
}
impl Device for FarDev {
    type RxToken<'a> = FRx;
    type TxToken<'a> = FTx<'a>;
    fn receive(&mut self, _: SInstant) -> Option<(FRx, FTx<'_>)> {
        let p = self.rx.pop_front()?;
        Some((FRx(p), FTx(&mut self.out)))
    }
    fn transmit(&mut self, _: SInstant) -> Option<FTx<'_>> {
        Some(FTx(&mut self.out))
    }
    fn capabilities(&self) -> DeviceCapabilities {
        let mut c = DeviceCapabilities::default();
        c.medium = Medium::Ip;
        c.max_transmission_unit = 1280;
        c
    }
}

fn far_socket(port: u16) -> tcp::Socket<'static> {
    let mut s = tcp::Socket::new(tcp::SocketBuffer::new(vec![0; 1 << 20]), tcp::SocketBuffer::new(vec![0; 1 << 20]));
    s.set_nagle_enabled(false);
    s.listen(port).unwrap();
    s
}

struct Rig {
    streams: Arc<Streams>,
    stop: Arc<AtomicBool>,
    far: Option<std::thread::JoinHandle<()>>,
}
impl Drop for Rig {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(t) = self.far.take() {
            let _ = t.join();
        }
        self.streams.stop();
    }
}

fn rig(link: Link) -> Rig {
    let (q, from_engine) = sync_channel::<Vec<u8>>(link.queue);
    let streams = Streams::start(OWN, 1280, mesh_out(q)).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let far = {
        let (streams, stop) = (streams.clone(), stop.clone());
        std::thread::spawn(move || far_loop(link, &streams, &from_engine, &stop))
    };
    Rig { streams, stop, far: Some(far) }
}

fn far_loop(link: Link, streams: &Streams, from_engine: &Receiver<Vec<u8>>, stop: &AtomicBool) {
    let t0 = Instant::now();
    let now_s = || SInstant::from_micros(t0.elapsed().as_micros() as i64);
    let mut dev = FarDev { rx: VecDeque::new(), out: Vec::new() };
    let mut iface = Interface::new(Config::new(HardwareAddress::Ip), &mut dev, now_s());
    iface.update_ip_addrs(|a| {
        let _ = a.push(IpCidr::new(IpAddress::Ipv6(FAR), 8));
    });
    let mut sockets = SocketSet::new(vec![]);
    let mut ls: Vec<(u16, SocketHandle)> = Vec::new();
    for port in [ECHO, SINK, SOURCE] {
        for _ in 0..4 {
            ls.push((port, sockets.add(far_socket(port))));
        }
    }
    let src = vec![0x5au8; 64 * 1024];
    let mut buf = vec![0u8; 64 * 1024];
    let mut to_far: VecDeque<(Instant, Vec<u8>)> = VecDeque::new();
    let mut to_engine: VecDeque<(Instant, Vec<u8>)> = VecDeque::new();
    let mut wire_free = Instant::now();
    while !stop.load(Ordering::Relaxed) {
        let now = Instant::now();
        // The mesh link drains its queue at `bw`.
        while wire_free <= now {
            let Ok(p) = from_engine.try_recv() else { break };
            let start = wire_free.max(now);
            wire_free = if link.bw == 0 { start } else { start + Duration::from_nanos(p.len() as u64 * 1_000_000_000 / link.bw) };
            to_far.push_back((wire_free + link.one_way, p));
        }
        while to_far.front().is_some_and(|(t, _)| *t <= now) {
            dev.rx.push_back(to_far.pop_front().unwrap().1);
        }
        iface.poll(now_s(), &mut dev, &mut sockets);
        for (port, h) in ls.iter_mut() {
            let s = sockets.get_mut::<tcp::Socket>(*h);
            match *port {
                ECHO => {
                    while s.can_recv() && s.can_send() {
                        let n = s.recv_slice(&mut buf[..(s.send_capacity() - s.send_queue()).min(64 * 1024)]).unwrap_or(0);
                        if n == 0 {
                            break;
                        }
                        s.send_slice(&buf[..n]).unwrap();
                    }
                }
                SINK => while s.can_recv() && s.recv_slice(&mut buf).unwrap_or(0) > 0 {},
                _ => {
                    if s.may_send() {
                        let _ = s.send_slice(&src);
                    }
                }
            }
            if !s.is_open() || matches!(s.state(), tcp::State::CloseWait) {
                s.abort();
                sockets.remove(*h);
                *h = sockets.add(far_socket(*port));
            }
        }
        iface.poll(now_s(), &mut dev, &mut sockets);
        for p in dev.out.drain(..) {
            to_engine.push_back((now + link.one_way, p));
        }
        while to_engine.front().is_some_and(|(t, _)| *t <= now) {
            let p = to_engine.pop_front().unwrap().1;
            streams.take(&p);
        }
        std::thread::yield_now();
    }
}

/// A spliced stream to the far `port`, past its token.
fn open(r: &Rig, port: u16) -> TcpStream {
    let o = r.streams.offer(FAR, port).unwrap();
    let mut c = TcpStream::connect(("127.0.0.1", o.port)).unwrap();
    c.set_nodelay(true).unwrap();
    c.write_all(format!("{}\n", o.token).as_bytes()).unwrap();
    let mut line = Vec::new();
    let mut b = [0u8; 1];
    while c.read(&mut b).unwrap() == 1 && b[0] != b'\n' {
        line.push(b[0]);
    }
    assert_eq!(line, o.proof.as_bytes());
    c
}

fn echo_once(c: &mut TcpStream) -> Duration {
    let t = Instant::now();
    c.write_all(&[7]).unwrap();
    let mut b = [0u8; 1];
    c.read_exact(&mut b).unwrap();
    t.elapsed()
}

fn pct(v: &mut [Duration], p: usize) -> f64 {
    v.sort();
    v[(v.len() * p / 100).min(v.len() - 1)].as_secs_f64() * 1000.0
}

fn echo_run(link: Link, idle: Duration, n: usize) -> (f64, f64) {
    let r = rig(link);
    let mut c = open(&r, ECHO);
    for _ in 0..5 {
        echo_once(&mut c);
    }
    let mut v: Vec<Duration> = (0..n)
        .map(|_| {
            if !idle.is_zero() {
                std::thread::sleep(idle);
            }
            echo_once(&mut c)
        })
        .collect();
    (pct(&mut v, 50), pct(&mut v, 90))
}

fn bulk(link: Link, port: u16, bytes: usize) -> f64 {
    let r = rig(link);
    let mut c = open(&r, port);
    c.set_read_timeout(Some(Duration::from_secs(60))).unwrap();
    let mut b = vec![0u8; 256 * 1024];
    let t = Instant::now();
    let mut done = 0;
    while done < bytes {
        let n = if port == SINK { c.write(&b[..(bytes - done).min(b.len())]).unwrap() } else { c.read(&mut b).unwrap() };
        assert!(n > 0);
        done += n;
    }
    if port == SINK {
        // Sent means handed to the engine: wait until the engine has sent it all.
        while r.streams.counters.tx.load(Ordering::Relaxed) < bytes as u64 {
            std::thread::sleep(Duration::from_micros(200));
        }
    }
    bytes as f64 / t.elapsed().as_secs_f64() / 1e6
}

/// Keystroke echoes on one stream while another uploads into a slow link.
fn contended(link: Link) -> (f64, f64, f64) {
    let r = rig(link);
    let mut up = open(&r, SINK);
    let mut keys = open(&r, ECHO);
    let total = 8 * 1024 * 1024usize;
    let t = Instant::now();
    let writer = std::thread::spawn(move || {
        let b = vec![1u8; 64 * 1024];
        let mut done = 0;
        while done < total {
            done += up.write(&b).unwrap();
        }
        up
    });
    std::thread::sleep(Duration::from_millis(200));
    let mut v = Vec::new();
    while !writer.is_finished() && v.len() < 200 {
        std::thread::sleep(Duration::from_millis(20));
        v.push(echo_once(&mut keys));
    }
    let _up = writer.join().unwrap();
    while r.streams.counters.tx.load(Ordering::Relaxed) < total as u64 {
        std::thread::sleep(Duration::from_micros(200));
    }
    let mbs = total as f64 / t.elapsed().as_secs_f64() / 1e6;
    (pct(&mut v, 50), pct(&mut v, 90), mbs)
}

#[test]
#[ignore]
fn perf_all() {
    let (p50, p90) = echo_run(FAST, Duration::from_millis(20), 200);
    println!("PERF echo after 20 ms idle: p50 {p50:.2} ms p90 {p90:.2} ms");
    let (p50, p90) = echo_run(FAST, Duration::ZERO, 500);
    println!("PERF echo back-to-back:     p50 {p50:.2} ms p90 {p90:.2} ms");
    println!("PERF bulk app->mesh 0 ms RTT:  {:.0} MB/s", bulk(FAST, SINK, 256 << 20));
    println!("PERF bulk mesh->app 0 ms RTT:  {:.0} MB/s", bulk(FAST, SOURCE, 256 << 20));
    for rtt in [30u64, 100] {
        let link = Link { one_way: Duration::from_millis(rtt / 2), ..FAST };
        let n = if rtt == 30 { 32 << 20 } else { 8 << 20 };
        println!("PERF bulk mesh->app {rtt} ms RTT: {:.2} MB/s", bulk(link, SOURCE, n));
        println!("PERF bulk app->mesh {rtt} ms RTT: {:.2} MB/s", bulk(link, SINK, n));
    }
    let slow = Link { one_way: Duration::from_millis(5), bw: 4_000_000, queue: 64 };
    let (p50, p90, mbs) = contended(slow);
    println!("PERF full queue (4 MB/s link, 64-pkt queue, 10 ms RTT): keystroke p50 {p50:.1} ms p90 {p90:.1} ms, upload {mbs:.2} MB/s");
}

/// The queue small enough that a 64 KB window fills it too: the full-queue
/// path itself (sleep vs hold back), not the window size.
#[test]
#[ignore]
fn perf_full_queue() {
    for queue in [16usize, 64] {
        let slow = Link { one_way: Duration::from_millis(5), bw: 4_000_000, queue };
        let (p50, p90, mbs) = contended(slow);
        println!("PERF full queue (4 MB/s link, {queue}-pkt queue, 10 ms RTT): keystroke p50 {p50:.1} ms p90 {p90:.1} ms, upload {mbs:.2} MB/s");
    }
}

/// Fix 1 stays in: the engine wakes on the app's write instead of on a 5 ms
/// poll (it measured 7.5 ms per back-to-back round trip before).
#[test]
fn round_trips_do_not_wait_for_a_poll_timer() {
    let (p50, _) = echo_run(FAST, Duration::ZERO, 100);
    assert!(p50 < 3.0, "back-to-back echo p50 {p50:.2} ms");
}
