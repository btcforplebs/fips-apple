//! The node's log, one formatted line per callback. A packet tunnel has no
//! terminal, so the app takes the lines (into `os_log`, or a log tail on the
//! status screen). With no sink set, lines go to stderr.

use std::io::Write;
use std::sync::{Mutex, Once};

/// Receives one log line (no trailing newline).
pub type LogSink = Box<dyn Fn(&str) + Send + 'static>;

static SINK: Mutex<Option<LogSink>> = Mutex::new(None);

/// Send log lines to `sink` (None: back to stderr). `filter` is an
/// `EnvFilter` string such as `"info"` or `"info,fips=debug"`; it takes
/// effect on the first call only (the subscriber is process-wide), and
/// `RUST_LOG` beats it when set.
pub fn set_log_sink(sink: Option<LogSink>, filter: &str) {
    *SINK.lock().unwrap_or_else(|e| e.into_inner()) = sink;
    init(filter);
}

pub(crate) fn init(filter: &str) {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        use tracing_subscriber::prelude::*;
        let filter = tracing_subscriber::EnvFilter::try_from_default_env()
            .or_else(|_| tracing_subscriber::EnvFilter::try_new(filter))
            .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
        let _ = tracing_subscriber::registry()
            .with(filter)
            .with(tracing_subscriber::fmt::layer().with_ansi(false).with_writer(|| Line(Vec::new())))
            .try_init();
    });
}

/// One event's text; handed to the sink when the formatter drops it.
struct Line(Vec<u8>);

impl Write for Line {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl Drop for Line {
    fn drop(&mut self) {
        if self.0.is_empty() {
            return;
        }
        let text = String::from_utf8_lossy(&self.0);
        let text = text.trim_end_matches('\n');
        // try_lock: a sink that logs would otherwise deadlock on itself.
        match SINK.try_lock() {
            Ok(guard) => match guard.as_ref() {
                Some(sink) => sink(text),
                None => {
                    let _ = writeln!(std::io::stderr(), "{text}");
                }
            },
            Err(_) => {
                let _ = writeln!(std::io::stderr(), "{text}");
            }
        }
    }
}
