//! Servers that misbehave: canned HTTP answers, and what Hop must not do with them.

mod support;

use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

use hop_core::domain::error::{HopError, Result};
use hop_core::domain::file::{FileSystem, Resume};
use hop_core::domain::host_key::RejectUnknown;
use hop_core::domain::connection::{ConnectionSettings, Connector};
use hop_core::domain::site::{Site, TransferProtocol};
use hop_core::infrastructure::activity_log::MemoryLog;
use hop_core::infrastructure::connector::ProtocolConnector;
use hop_core::infrastructure::known_hosts::KnownHosts;
use support::tree;

type Requests = Arc<Mutex<Vec<String>>>;

/// Answers each request with the next canned response, then keeps giving the last one.
fn serve(answers: Vec<String>) -> (u16, Requests) {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let (port, seen) = (l.local_addr().unwrap().port(), Requests::default());
    let log = seen.clone();
    std::thread::spawn(move || {
        for mut s in l.incoming().flatten() {
            let mut head = Vec::new();
            let mut b = [0; 4096];
            while !head.windows(4).any(|w| w == b"\r\n\r\n") {
                match s.read(&mut b) {
                    Ok(n @ 1..) => head.extend(&b[..n]),
                    _ => break,
                }
            }
            let n = { let mut l = log.lock().unwrap(); l.push(String::from_utf8_lossy(&head).into_owned()); l.len() - 1 };
            let _ = s.write_all(answers[n.min(answers.len() - 1)].as_bytes());
        }
    });
    (port, seen)
}

/// Says one thing to everyone who connects, then hangs up.
fn speak(text: &'static str) -> u16 {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = l.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for mut s in l.incoming().flatten() {
            let _ = s.write_all(text.as_bytes());
        }
    });
    port
}

/// Says one thing, then stays on the line without another word.
fn go_quiet(text: &'static str) -> u16 {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = l.local_addr().unwrap().port();
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for mut s in l.incoming().flatten() {
            let _ = s.write_all(text.as_bytes());
            held.push(s);
        }
    });
    port
}

fn answer(status: &str, headers: &str, body: &str) -> String {
    format!("HTTP/1.1 {status}\r\nConnection: close\r\nContent-Length: {}\r\n{headers}\r\n{body}", body.len())
}

fn multistatus(hrefs: &[&str]) -> String {
    let items: String = hrefs.iter().map(|h| format!("<D:response><D:href>{h}</D:href><D:getcontentlength>4</D:getcontentlength></D:response>")).collect();
    answer("207 Multi-Status", "", &format!("<D:multistatus xmlns:D=\"DAV:\">{items}</D:multistatus>"))
}

async fn open(protocol: TransferProtocol, port: u16) -> Result<Arc<dyn FileSystem>> {
    let dir = std::env::temp_dir().join("hop-no-such-folder/known_hosts");
    let c = ProtocolConnector::new(KnownHosts { primary: dir, extra: vec![] }, Arc::new(MemoryLog::default()));
    c.configure(ConnectionSettings::new(5, false));
    let site = Site { protocol, host: "127.0.0.1".into(), port, username: "u".into(), ..Site::local() };
    c.open(&site, Some("secret".into()), Arc::new(RejectUnknown)).await
}

#[tokio::test]
async fn never_follows_a_redirect_with_the_password() {
    let (thief, stolen) = serve(vec![multistatus(&["/"])]);
    for protocol in [TransferProtocol::WebDav, TransferProtocol::S3] {
        let (port, asked) = serve(vec![answer("307 Temporary Redirect", &format!("Location: http://127.0.0.1:{thief}/\r\n"), "")]);
        assert!(open(protocol, port).await.is_err());
        assert_eq!(asked.lock().unwrap().len(), 1);
    }
    assert!(stolen.lock().unwrap().is_empty());
}

#[tokio::test]
async fn webdav_names_never_leave_the_folder() {
    let bad = ["/", "/..", "/%2e%2e", "/a%0d%0ab", "/x%5c..%5cy", "/%00", "http://elsewhere/..", "/ok.txt"];
    let (port, _) = serve(vec![multistatus(&["/"]), multistatus(&bad)]);
    let names: Vec<_> = open(TransferProtocol::WebDav, port).await.unwrap().list("/").await.unwrap().into_iter().map(|e| e.path).collect();
    assert_eq!(names, ["/ok.txt"]);
}

#[tokio::test]
async fn s3_names_never_leave_the_folder() {
    let keys = ["../../evil", "..", ".", "/abs", "a\\b", "ok.txt"].map(|k| format!("<Contents><Key>{k}</Key><Size>4</Size></Contents>")).join("");
    let ok = answer("200 OK", "", "<ListAllMyBucketsResult/>");
    let (port, seen) = serve(vec![ok, answer("200 OK", "", &format!("<ListBucketResult>{keys}<CommonPrefixes><Prefix>../</Prefix></CommonPrefixes></ListBucketResult>"))]);
    let names: Vec<_> = open(TransferProtocol::S3, port).await.unwrap().list("/bucket").await.unwrap().into_iter().map(|e| e.path).collect();
    assert_eq!(names, ["/bucket/ok.txt"]);
    assert!(seen.lock().unwrap().iter().all(|r| !r.contains("secret")), "the secret key is never sent, only signatures");
}

/// A server that swaps the file halfway, or answers with the wrong part of it.
#[tokio::test]
async fn never_joins_two_versions_of_a_file() {
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("f");
    let cut = "HTTP/1.1 200 OK\r\nETag: \"one\"\r\nContent-Length: 10\r\n\r\n11111".to_string();
    let part = |tag: &str, range: &str| answer("206 Partial Content", &format!("ETag: \"{tag}\"\r\nContent-Range: bytes {range}/10\r\n"), "22222");
    for second in [part("two", "5-9"), part("one", "8-9"), part("one", "junk")] {
        let (port, seen) = serve(vec![multistatus(&["/"]), cut.clone(), second, answer("200 OK", "ETag: \"two\"\r\n", "2222222222")]);
        let fs = open(TransferProtocol::WebDav, port).await.unwrap();
        let mut resume = Resume::default();
        let mut tries = 0;
        while let Err(e) = fs.download("/f", &dest, &mut resume, &|_: u64| true).await {
            assert!(e.is_connection_lost(), "{e:?}");
            tries += 1;
            assert!(tries < 4);
        }
        assert!(seen.lock().unwrap()[2].to_lowercase().contains("range: bytes=5-"), "it did try to carry on");
        assert_eq!(tree(dir.path()), [("f".to_string(), b"2222222222".to_vec())].into());
    }
}

#[tokio::test]
async fn odd_answers_are_errors_not_crashes() {
    for a in ["", "garbage\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\nshort", "HTTP/1.1 999 ?\r\n\r\n"] {
        let (port, _) = serve(vec![a.into()]);
        for p in [TransferProtocol::WebDav, TransferProtocol::S3] {
            if let Ok(fs) = open(p, port).await {
                assert!(fs.list("/").await.is_err(), "{a:?}");
            }
        }
        // The same nonsense to the FTP and SFTP code, which let the server speak first.
        let port = speak(a);
        for p in [TransferProtocol::Ftp, TransferProtocol::Sftp] {
            assert!(matches!(open(p, port).await, Err(HopError::Connection { .. } | HopError::Remote { .. })), "{a:?}");
        }
    }
}

/// Accepting the connection and then saying nothing must not hang Hop.
#[tokio::test]
async fn silent_servers_time_out() {
    let tries = [(TransferProtocol::Ftp, ""), (TransferProtocol::Ftp, "220 hello\r\n"), (TransferProtocol::Sftp, ""), (TransferProtocol::Sftp, "SSH-2.0-quiet\r\n")];
    let all = tries.map(|(p, says)| async move {
        let r = tokio::time::timeout(std::time::Duration::from_secs(12), open(p, go_quiet(says))).await;
        let e = r.unwrap_or_else(|_| panic!("{p:?} after {says:?} waits forever")).err().unwrap();
        assert!(e.to_string().contains("Timed out"), "{p:?}: {e}");
    });
    futures::future::join_all(all).await;
}

#[tokio::test]
async fn a_list_without_end_is_refused() {
    let page = "<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>again</NextContinuationToken></ListBucketResult>";
    let (port, seen) = serve(vec![answer("200 OK", "", "<ListAllMyBucketsResult/>"), answer("200 OK", "", page)]);
    let e = open(TransferProtocol::S3, port).await.unwrap().list("/bucket").await.unwrap_err();
    assert!(e.to_string().contains("no end"), "{e}");
    assert_eq!(seen.lock().unwrap().len(), 3);
}

/// What passes by itself is tried again; what doesn't is not.
#[tokio::test]
async fn tells_a_busy_server_from_a_refusal() {
    let xml = |code: &str| format!("<Error><Code>{code}</Code><Message>m</Message></Error>");
    for (status, body, busy) in [
        ("503 Slow Down", xml("SlowDown"), true),
        ("429 Too Many Requests", String::new(), true),
        ("400 Bad Request", xml("RequestTimeout"), true),
        ("403 Forbidden", xml("AccessDenied"), false),
    ] {
        let (s3, _) = serve(vec![answer("200 OK", "", "<ListAllMyBucketsResult/>"), answer(status, "", &body)]);
        let e = open(TransferProtocol::S3, s3).await.unwrap().list("/bucket").await.unwrap_err();
        assert_eq!(matches!(e, HopError::Busy { .. }), busy, "S3 {status}: {e:?}");
        if !status.starts_with("400") {
            let (dav, _) = serve(vec![multistatus(&["/"]), answer(status, "", "")]);
            let e = open(TransferProtocol::WebDav, dav).await.unwrap().list("/").await.unwrap_err();
            assert_eq!(matches!(e, HopError::Busy { .. }), busy, "WebDAV {status}: {e:?}");
        }
    }
    let (full, _) = serve(vec![multistatus(&["/"]), answer("507 Insufficient Storage", "", "")]);
    let e = open(TransferProtocol::WebDav, full).await.unwrap().mkdir("/x").await.unwrap_err();
    assert!(matches!(e, HopError::NoSpace { .. }), "{e:?}");
}

/// An FTP server that names another computer for its data, and never answers DELE.
fn scheming_ftp() -> u16 {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = l.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for s in l.incoming().flatten() {
            std::thread::spawn(move || {
                let data = TcpListener::bind("127.0.0.1:0").unwrap();
                let at = data.local_addr().unwrap().port();
                let mut out = s.try_clone().unwrap();
                let mut say = |t: String| out.write_all(format!("{t}\r\n").as_bytes()).unwrap();
                say("220 hello".into());
                for line in std::io::BufRead::lines(std::io::BufReader::new(s)).map_while(std::io::Result::ok) {
                    match line.split(' ').next().unwrap() {
                        "USER" => say("331 password".into()),
                        "PASS" => say("230 in".into()),
                        "PWD" => say("257 \"/\" is here".into()),
                        "PASV" => say(format!("227 Entering Passive Mode (203,0,113,1,{},{})", at >> 8, at & 255)),
                        "MLSD" => {
                            say("150 here".into());
                            data.accept().unwrap().0.write_all(b"type=file;size=1; a\r\n").unwrap();
                            say("226 done".into());
                        }
                        "DELE" => {}
                        _ => say("200 fine".into()),
                    }
                }
            });
        }
    });
    port
}

#[tokio::test]
async fn ftp_data_only_comes_from_the_server_itself() {
    let fs = open(TransferProtocol::Ftp, scheming_ftp()).await.unwrap();
    let list = tokio::time::timeout(std::time::Duration::from_secs(5), fs.list("/")).await.expect("went to 203.0.113.1").unwrap();
    assert_eq!(list.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(), ["a"]);

    // Giving up halfway leaves replies out of step, so the connection isn't used again.
    assert!(!fs.is_closed());
    assert!(tokio::time::timeout(std::time::Duration::from_millis(200), fs.remove_file("/a")).await.is_err());
    assert!(fs.is_closed());
    assert!(fs.list("/").await.unwrap_err().is_connection_lost());
}
