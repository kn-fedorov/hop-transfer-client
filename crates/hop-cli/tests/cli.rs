//! The `hop` command, run the way a person or a script would.

#[path = "../../hop-core/tests/support/real.rs"]
mod real;

use std::io::Write;
use std::path::Path;
use std::process::{Command, Output, Stdio};

fn hop(home: &Path, args: &[&str], password: &str, input: &str) -> Output {
    let mut c = Command::new(env!("CARGO_BIN_EXE_hop"));
    c.args(args).env("HOP_HOME", home).env("HOP_PASSWORD", password).env("HOP_REGION", "eu-west-1");
    c.env_remove("HOP_KEY").env_remove("HOP_AGENT");
    let mut p = c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
    let _ = p.stdin.take().unwrap().write_all(input.as_bytes());
    p.wait_with_output().unwrap()
}

fn said(o: &Output) -> String {
    format!("{}{}", String::from_utf8_lossy(&o.stdout), String::from_utf8_lossy(&o.stderr))
}

#[test]
fn mistakes_get_a_message_and_a_failing_exit_code() {
    let home = tempfile::tempdir().unwrap();
    for (args, want) in [
        (&[][..], "usage:"),
        (&["ls"], "usage:"),
        (&["frobnicate", "x"], "usage:"),
        (&["ls", "example.com"], "scheme"),
        (&["ls", "gopher://x/"], "unknown scheme gopher"),
        (&["ls", "sftp://x:notaport/"], "bad port"),
        (&["ls", "ftp://127.0.0.1:1/"], "connect"),
    ] {
        let o = hop(home.path(), args, "topsecret", "");
        assert_eq!(o.status.code(), Some(1), "{args:?}");
        assert!(said(&o).contains(want), "{args:?}: {}", said(&o));
        assert!(!said(&o).contains("topsecret"));
    }
}

#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn put_ls_get_on_every_protocol() {
    let s = real::start(|_| {});
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("photos");
    std::fs::create_dir(&src).unwrap();
    std::fs::write(src.join("a b.txt"), "hello").unwrap();
    let source = src.to_string_lossy();
    for (scheme, port, base) in [("sftp", "sftp", ""), ("ftp", "ftp", ""), ("dav", "dav", "/dav"), ("s3", "s3", "/bucket")] {
        let url = |p: &str| format!("{scheme}://{}@127.0.0.1:{}{base}{p}", real::USER, s.port(port));
        let run = |args: &[&str]| {
            let o = hop(dir.path(), args, real::PASSWORD, "yes\n");
            assert!(o.status.success(), "{scheme} {args:?}: {}", said(&o));
            said(&o)
        };
        run(&["put", &source, &url("/")]);
        assert!(run(&["ls", &url("/photos")]).contains("5  a b.txt"), "{scheme}");
        let out = dir.path().join(scheme);
        std::fs::create_dir(&out).unwrap();
        run(&["get", &url("/photos"), &out.to_string_lossy()]);
        assert_eq!(std::fs::read(out.join("photos/a b.txt")).unwrap(), b"hello", "{scheme}");
        let missing = hop(dir.path(), &["get", &url("/nope"), "."], real::PASSWORD, "");
        assert_eq!(missing.status.code(), Some(1), "{scheme}");
        assert_eq!(hop(dir.path(), &["ls", &url("/")], "wrong", "").status.code(), Some(1), "{scheme}");
    }
}

#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn asks_before_trusting_a_new_server() {
    let s = real::start(|_| {});
    let home = tempfile::tempdir().unwrap();
    let url = format!("sftp://{}@127.0.0.1:{}/", real::USER, s.port("sftp"));
    for (answer, ok) in [("", false), ("no\n", false), ("yes\n", true), ("", true)] {
        let o = hop(home.path(), &["ls", &url], real::PASSWORD, answer);
        assert_eq!(o.status.success(), ok, "{answer:?}: {}", said(&o));
    }
}

/// What sleep does to a program: it stands still for longer than any timeout, and finds
/// its connections gone when it goes on. Both ways, on every protocol at once.
#[test]
#[ignore = "needs the test servers: scripts/test.sh servers"]
fn transfers_go_on_after_sleep() {
    let s = real::start(|_| {});
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("slept.bin");
    let data: Vec<u8> = (0..10u32 << 20).flat_map(|i| i.wrapping_mul(0x9e37_79b1).to_le_bytes()).collect(); // 40 MB
    std::fs::write(&src, &data).unwrap();
    std::thread::scope(|scope| {
        for (scheme, port, base) in [("sftp", "sftp", ""), ("ftp", "ftp", ""), ("dav", "dav", "/dav"), ("s3", "s3", "/bucket")] {
            let (dir, src, data) = (dir.path(), &src, &data);
            scope.spawn(move || {
                let line = real::Trouble::new(s.port(port), scheme == "ftp", 8 << 20);
                let home = dir.join(format!("home-{scheme}"));
                let out = dir.join(scheme);
                std::fs::create_dir(&out).unwrap();
                let url = |p: &str| format!("{scheme}://{}@127.0.0.1:{}{base}{p}", real::USER, line.port);
                for args in [["put", src.to_str().unwrap(), &url("/")], ["get", &url("/slept.bin"), out.to_str().unwrap()]] {
                    let mut c = Command::new(env!("CARGO_BIN_EXE_hop"));
                    c.args(args).env("HOP_HOME", &home).env("HOP_PASSWORD", real::PASSWORD).env("HOP_REGION", "eu-west-1");
                    c.env_remove("HOP_KEY").env_remove("HOP_AGENT");
                    let mut p = c.stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::piped()).spawn().unwrap();
                    p.stdin.take().unwrap().write_all(b"yes\n").unwrap();
                    line.after(12 << 20);
                    let signal = |name: &str| assert!(Command::new("kill").args([name, &p.id().to_string()]).status().unwrap().success());
                    signal("-STOP");
                    std::thread::sleep(std::time::Duration::from_secs(35));
                    line.cut();
                    std::thread::sleep(std::time::Duration::from_secs(35));
                    signal("-CONT");
                    let o = p.wait_with_output().unwrap();
                    assert!(o.status.success(), "{scheme} {}: {}", args[0], said(&o));
                }
                assert!(std::fs::read(out.join("slept.bin")).unwrap() == *data, "{scheme}: came back different");
            });
        }
    });
}
