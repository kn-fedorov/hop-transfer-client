//! Starts the servers in `tests/servers/servers.py`, once per test program.
#![allow(dead_code)]

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

pub const USER: &str = "tester";
pub const PASSWORD: &str = "hop-test-pw";

pub struct Servers {
    pub home: PathBuf,
    ports: serde_json::Value,
    /// Held so its input stays open: the servers stop when this program ends.
    _process: Child,
    _dir: tempfile::TempDir,
}

impl Servers {
    pub fn port(&self, name: &str) -> u16 {
        self.ports[name].as_u64().unwrap() as u16
    }
}

/// `prepare` may add files, such as `authorized_keys`, before they start.
pub fn start(prepare: impl FnOnce(&std::path::Path)) -> &'static Servers {
    static SERVERS: OnceLock<Servers> = OnceLock::new();
    SERVERS.get_or_init(|| {
        let python = std::env::var("HOP_TEST_PYTHON").expect("run these with scripts/test.sh servers");
        let dir = tempfile::tempdir().unwrap();
        prepare(dir.path());
        let script = concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/servers/servers.py");
        let mut process = Command::new(python).arg(script).arg(dir.path()).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        let mut line = String::new();
        BufReader::new(process.stdout.take().unwrap()).read_line(&mut line).unwrap();
        let ports = serde_json::from_str(&line).expect("the test servers didn't start");
        Servers { home: dir.path().to_path_buf(), ports, _process: process, _dir: dir }
    })
}

/// A line with a delay each way and a speed limit per connection.
#[derive(Clone, Copy)]
pub struct Line {
    pub delay: Duration,
    pub bytes_per_second: u64,
}

/// Forwards a port over such a line.
pub fn line(to: u16, l: Line) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for a in listener.incoming().flatten() {
            let Ok(b) = TcpStream::connect(("127.0.0.1", to)) else { return };
            for s in [&a, &b] {
                s.set_nodelay(true).unwrap();
            }
            for (mut r, mut w) in [(a.try_clone().unwrap(), b.try_clone().unwrap()), (b, a)] {
                let (tx, rx) = std::sync::mpsc::sync_channel::<(Instant, Vec<u8>)>(256);
                std::thread::spawn(move || {
                    let mut buf = vec![0; 16 << 10];
                    while let Ok(n @ 1..) = r.read(&mut buf) {
                        std::thread::sleep(Duration::from_secs_f64(n as f64 / l.bytes_per_second as f64));
                        if tx.send((Instant::now() + l.delay, buf[..n].to_vec())).is_err() {
                            break;
                        }
                    }
                });
                std::thread::spawn(move || {
                    for (when, data) in rx {
                        std::thread::sleep(when.saturating_duration_since(Instant::now()));
                        if w.write_all(&data).is_err() {
                            break;
                        }
                    }
                    let _ = w.shutdown(std::net::Shutdown::Both);
                });
            }
        }
    });
    port
}

/// A forwarded port whose line can be broken in the ways real ones break.
#[derive(Clone)]
pub struct Trouble {
    pub port: u16,
    to: u16,
    bytes_per_second: u64,
    /// Rewrite the data ports an FTP server names, so its data takes this line too.
    ftp: bool,
    state: Arc<LineState>,
}

#[derive(Default)]
struct LineState {
    refuse: AtomicBool,
    frozen: AtomicBool,
    /// Connections made before this one get nothing through any more.
    alive_from: AtomicUsize,
    opened: AtomicUsize,
    moved: AtomicU64,
    open: Mutex<Vec<TcpStream>>,
}

impl Trouble {
    pub fn new(to: u16, ftp: bool, bytes_per_second: u64) -> Self {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let t = Trouble { port: l.local_addr().unwrap().port(), to, bytes_per_second, ftp, state: Arc::default() };
        let line = t.clone();
        std::thread::spawn(move || {
            for a in l.incoming().flatten() {
                line.join(a, line.to, line.ftp);
            }
        });
        t
    }

    fn join(&self, a: TcpStream, to: u16, control: bool) {
        if self.state.refuse.load(SeqCst) {
            return;
        }
        let Ok(b) = TcpStream::connect(("127.0.0.1", to)) else { return };
        let number = self.state.opened.fetch_add(1, SeqCst);
        self.state.open.lock().unwrap().extend([a.try_clone().unwrap(), b.try_clone().unwrap()]);
        for (mut r, mut w, from_server) in [(a.try_clone().unwrap(), b.try_clone().unwrap(), false), (b, a, true)] {
            let line = self.clone();
            std::thread::spawn(move || {
                let mut buf = vec![0; 32 << 10];
                while let Ok(n @ 1..) = r.read(&mut buf) {
                    std::thread::sleep(Duration::from_secs_f64(n as f64 / line.bytes_per_second as f64));
                    while line.state.frozen.load(SeqCst) || number < line.state.alive_from.load(SeqCst) {
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    let data = if control && from_server { line.with_our_port(&buf[..n]) } else { buf[..n].to_vec() };
                    if w.write_all(&data).is_err() {
                        break;
                    }
                    line.state.moved.fetch_add(n as u64, SeqCst);
                }
                let _ = w.shutdown(std::net::Shutdown::Write);
            });
        }
    }

    /// Puts a port of this line in place of the one in "227 Entering Passive Mode (h,h,h,h,p,p)".
    fn with_our_port(&self, reply: &[u8]) -> Vec<u8> {
        let text = String::from_utf8_lossy(reply).into_owned();
        let Some(at) = text.find("227 ") else { return reply.to_vec() };
        let (open, close) = (at + text[at..].find('(').unwrap(), at + text[at..].find(')').unwrap());
        let n: Vec<u16> = text[open + 1..close].split(',').map(|n| n.parse().unwrap()).collect();
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let ours = l.local_addr().unwrap().port();
        let line = self.clone();
        std::thread::spawn(move || {
            if let Ok((a, _)) = l.accept() {
                line.join(a, n[4] * 256 + n[5], false);
            }
        });
        format!("{}(127,0,0,1,{},{}{}", &text[..open], ours >> 8, ours & 255, &text[close..]).into_bytes()
    }

    pub fn opened(&self) -> usize {
        self.state.opened.load(SeqCst)
    }
    pub fn moved(&self) -> u64 {
        self.state.moved.load(SeqCst)
    }
    /// Waits until this many more bytes have passed.
    pub fn after(&self, bytes: u64) {
        let (goal, end) = (self.moved() + bytes, Instant::now() + Duration::from_secs(60));
        while self.moved() < goal {
            assert!(Instant::now() < end, "only {} of {goal} bytes passed", self.moved());
            std::thread::sleep(Duration::from_millis(5));
        }
    }
    /// Hangs up every connection.
    pub fn cut(&self) {
        for s in self.state.open.lock().unwrap().drain(..) {
            let _ = s.shutdown(std::net::Shutdown::Both);
        }
    }
    pub fn refuse(&self, yes: bool) {
        self.state.refuse.store(yes, SeqCst);
    }
    /// Holds everything back; nothing is lost.
    pub fn freeze(&self, yes: bool) {
        self.state.frozen.store(yes, SeqCst);
    }
    /// What there is now stays open but dead silent, as after a change of network. New connections work.
    pub fn strand(&self) {
        self.state.alive_from.store(self.opened(), SeqCst);
    }
}
