//! `hop`: command line client on the same engine as the app.
//!
//!   hop ls  <url>                 list a folder
//!   hop get <url> <local-dir>     download a file or folder
//!   hop put <local> <url-dir>     upload a file or folder
//!
//! URLs look like sftp://user@host:port/path, ftp://..., ftps://... (explicit TLS),
//! ftpsi://... (implicit TLS). The password or key passphrase comes from
//! HOP_PASSWORD; HOP_KEY=path selects key auth, HOP_AGENT=1 ssh-agent.
//! Unknown SSH host keys are shown and must be confirmed on the terminal.

use std::io::{BufRead, Write};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use hop_core::domain::file::FileEntry;
use hop_core::domain::host_key::{HostKeyInfo, HostKeyVerifier};
use hop_core::domain::path;
use hop_core::domain::site::{AuthMethod, Site, TransferProtocol};
use hop_core::domain::transfer::{ConflictAction, ConflictReply, TransferConflict, TransferObserver, TransferState, TransferUpdate};
use hop_core::interface::ffi::{connect, drifts_files_wait, TransferQueue};

struct AskOnTerminal;

#[async_trait]
impl HostKeyVerifier for AskOnTerminal {
    async fn trust_new_host(&self, key: HostKeyInfo) -> bool {
        eprintln!("The authenticity of host '{}:{}' can't be established.", key.host, key.port);
        eprintln!("{} key fingerprint is {}.", key.key_type, key.fingerprint);
        eprint!("Trust it and continue connecting (yes/no)? ");
        let _ = std::io::stderr().flush();
        let mut line = String::new();
        let _ = std::io::stdin().lock().read_line(&mut line);
        line.trim().eq_ignore_ascii_case("yes")
    }
}

fn parse_url(url: &str) -> Result<(Site, String), String> {
    let (scheme, rest) = url.split_once("://").ok_or("expected scheme://host/path")?;
    let protocol = match scheme {
        "sftp" => TransferProtocol::Sftp,
        "ftp" => TransferProtocol::Ftp,
        "ftps" => TransferProtocol::FtpsExplicit,
        "ftpsi" => TransferProtocol::FtpsImplicit,
        "dav" => TransferProtocol::WebDav,
        "davs" => TransferProtocol::WebDavs,
        "s3" => TransferProtocol::S3,
        other => return Err(format!("unknown scheme {other}")),
    };
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], rest[i..].to_string()),
        None => (rest, String::new()),
    };
    let (user, hostport) = match authority.rsplit_once('@') {
        Some((u, h)) => (u.to_string(), h),
        None => (std::env::var("USER").unwrap_or_default(), authority),
    };
    let (host, port) = match hostport.rsplit_once(':') {
        Some((h, p)) if !h.ends_with(']') || h.starts_with('[') => {
            (h.trim_matches(['[', ']']).to_string(), p.parse().map_err(|_| "bad port")?)
        }
        _ => (hostport.to_string(), protocol.default_port()),
    };
    let auth = if let Ok(key) = std::env::var("HOP_KEY") {
        AuthMethod::PrivateKey { path: key }
    } else if std::env::var("HOP_AGENT").is_ok() {
        AuthMethod::Agent
    } else {
        AuthMethod::Password
    };
    let site = Site {
        id: "cli".into(),
        name: host.clone(),
        protocol,
        host,
        port,
        username: user,
        auth,
        remote_path: String::new(),
        local_path: String::new(),
        folder: String::new(),
        region: std::env::var("HOP_REGION").unwrap_or_default(),
    };
    // WebDAV servers often serve only below a path, so start there rather than at "/".
    let mut site = site;
    if matches!(site.protocol, TransferProtocol::WebDav | TransferProtocol::WebDavs) {
        site.remote_path = if path.ends_with('/') { path.clone() } else { path::parent(&path) };
    }
    Ok((site, path))
}

struct PrintProgress {
    done: Mutex<Option<tokio::sync::oneshot::Sender<bool>>>,
}

impl TransferObserver for PrintProgress {
    fn on_saved(&self, _: u64, _: FileEntry) {}
    fn on_conflict(&self, c: TransferConflict) -> ConflictReply {
        eprintln!("\n{} already exists; replacing it.", c.name);
        ConflictReply { action: ConflictAction::Replace, apply_to_all: false }
    }

    fn on_access_lost(&self, _: u64, _: String, _: String) -> bool {
        false
    }

    fn on_update(&self, u: TransferUpdate) {
        let mb = |b: u64| b as f64 / 1_048_576.0;
        match &u.state {
            TransferState::Running => eprint!(
                "\r{}: {:.1}/{:.1} MiB, {}/{} files, {:.1} MiB/s   ",
                u.name, mb(u.bytes_done), mb(u.bytes_total), u.files_done, u.files_total, u.bytes_per_second / 1_048_576.0
            ),
            TransferState::Queued | TransferState::Paused => {}
            TransferState::Waiting { message } => eprintln!("\r{}: {message}          ", u.name),
            final_state => {
                eprintln!(
                    "\r{}: {:?}, {:.1} MiB in {} files, {:.1} MiB/s          ",
                    u.name, final_state, mb(u.bytes_done), u.files_done, u.bytes_per_second / 1_048_576.0
                );
                if let Some(tx) = self.done.lock().unwrap().take() {
                    let _ = tx.send(matches!(final_state, TransferState::Done));
                }
            }
        }
    }
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let code = match run(&args).await {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("hop: {e}");
            1
        }
    };
    std::process::exit(code);
}

async fn run(args: &[String]) -> Result<(), String> {
    if drifts_files_wait() {
        return Err("open the Hop app once first, so it can move what Drift saved".into());
    }
    let secret = std::env::var("HOP_PASSWORD").ok();
    match args.first().map(String::as_str) {
        Some("ls") if args.len() == 2 => {
            let (site, path) = parse_url(&args[1])?;
            let conn = connect(site, secret, Arc::new(AskOnTerminal)).await.map_err(|e| e.to_string())?;
            let dir = if path.is_empty() { conn.home_path() } else { path };
            let mut entries = conn.list(dir.clone()).await.map_err(|e| e.to_string())?;
            entries.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(a.name.cmp(&b.name)));
            println!("{dir}:");
            for e in entries {
                let kind = if e.is_dir { "d" } else if e.is_symlink { "l" } else { "-" };
                println!("{kind} {:>12}  {}", e.size, e.name);
            }
            conn.close().await;
            Ok(())
        }
        Some(cmd @ ("get" | "put")) if args.len() == 3 => {
            let (url, local) = if cmd == "get" { (&args[1], &args[2]) } else { (&args[2], &args[1]) };
            let (site, path) = parse_url(url)?;
            // Connect once interactively so a new host key can be confirmed.
            let conn = connect(site.clone(), secret.clone(), Arc::new(AskOnTerminal))
                .await
                .map_err(|e| e.to_string())?;
            let (tx, rx) = tokio::sync::oneshot::channel();
            let queue = TransferQueue::new(Arc::new(PrintProgress { done: Mutex::new(Some(tx)) }), 4);
            if cmd == "get" {
                let entry = conn.list(path::parent(&path)).await.map_err(|e| e.to_string())?
                    .into_iter()
                    .find(|e| e.path == path || e.name == path::file_name(&path))
                    .ok_or(format!("{path} not found"))?;
                queue.download(site, secret, vec![entry], local.clone());
            } else {
                let dir = if path.is_empty() { conn.home_path() } else { path };
                let abs = std::fs::canonicalize(local).map_err(|e| e.to_string())?;
                queue.upload(site, secret, vec![abs.to_string_lossy().into_owned()], dir);
            }
            let ok = rx.await.unwrap_or(false);
            conn.close().await;
            if ok { Ok(()) } else { Err("transfer failed".into()) }
        }
        _ => Err("usage: hop ls <url> | hop get <url> <local-dir> | hop put <local> <url-dir>".into()),
    }
}
