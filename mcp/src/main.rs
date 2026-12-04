//! magi-mcp: lets an AI operate the devices behind a MagiHost, over the Model Context Protocol.
//!
//!   magi-mcp                 talk MCP on stdin/stdout (what desktop AI apps start)
//!   magi-mcp serve           talk MCP over HTTP; with --public-url it is a gateway that cloud AIs sign in to
//!   magi-mcp setup <app>     on the Mac with MagiHost: connect an AI app in one step
//!   magi-mcp check           connect once and list the devices
//!   magi-mcp save <link>     remember the connection string from MagiHost's "AI 接入" menu

mod host;
mod http;
mod oauth;
mod rpc;
mod setup;
mod tools;

use std::path::PathBuf;

use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

use host::{Host, Link};

const HELP: &str = "magi-mcp: let an AI operate the devices behind MagiHost (Model Context Protocol)

  magi-mcp [--link LINK]                 MCP over stdin/stdout
  magi-mcp serve [--listen 127.0.0.1:7790] [--public-url https://...] [--passphrase ...]
                                         MCP over HTTP at /mcp. With --public-url: a gateway with sign-in
                                         (OAuth) for cloud AIs, to be put behind an HTTPS reverse proxy.
  magi-mcp setup APP [--view] [--unlock]  on the Mac that runs MagiHost: give an AI app its own pass and
                                         write its configuration. APP: claude-code, claude-desktop, codex,
                                         cursor, or all (every one found).
  magi-mcp grant [--name N] [--view] [--unlock]
                                         on that Mac: create a pass and print its connection string
  magi-mcp check                         connect once and list the devices
  magi-mcp save LINK                     remember the connection string

LINK is the connection string from MagiHost's menu (AI 接入 > 新建接入). It is taken from --link,
else the MAGI_LINK environment variable, else what `save` stored. --data DIR moves the data folder
(default ~/.magi-mcp).";

struct Args {
    cmd: String,
    rest: Vec<String>,
    link: Option<String>,
    data: PathBuf,
    listen: String,
    public: Option<String>,
    pass: Option<String>,
    name: Option<String>,
    view: bool,
    unlock: bool,
}

fn args() -> Result<Args, String> {
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    let mut a = Args {
        cmd: String::new(),
        rest: Vec::new(),
        link: None,
        data: std::env::var("MAGI_DATA").map(PathBuf::from).unwrap_or_else(|_| PathBuf::from(home).join(".magi-mcp")),
        listen: "127.0.0.1:7790".into(),
        public: None,
        pass: std::env::var("MAGI_PASSPHRASE").ok().filter(|s| !s.is_empty()),
        name: None,
        view: false,
        unlock: false,
    };
    let mut it = std::env::args().skip(1);
    while let Some(x) = it.next() {
        let mut value = |name: &str| it.next().ok_or(format!("{name} needs a value"));
        match x.as_str() {
            "--link" => a.link = Some(value("--link")?),
            "--data" => a.data = PathBuf::from(value("--data")?),
            "--listen" => a.listen = value("--listen")?,
            "--public-url" => a.public = Some(value("--public-url")?.trim_end_matches('/').to_string()),
            "--passphrase" => a.pass = Some(value("--passphrase")?),
            "--name" => a.name = Some(value("--name")?),
            "--view" => a.view = true,
            "--unlock" => a.unlock = true,
            "-h" | "--help" | "help" => a.cmd = "help".into(),
            s if s.starts_with("--") => return Err(format!("Unknown option {s}")),
            s if a.cmd.is_empty() => a.cmd = s.to_string(),
            s => a.rest.push(s.to_string()),
        }
    }
    if a.cmd.is_empty() {
        a.cmd = "stdio".into();
    }
    Ok(a)
}

pub fn write_private(path: &std::path::Path, text: &str) -> Result<(), String> {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    let tmp = path.with_extension("tmp");
    {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&tmp).map_err(|e| e.to_string())?;
        f.write_all(text.as_bytes()).map_err(|e| e.to_string())?;
    }
    std::fs::rename(&tmp, path).map_err(|e| e.to_string())
}

fn link(a: &Args) -> Result<Link, String> {
    let s = a
        .link
        .clone()
        .or_else(|| std::env::var("MAGI_LINK").ok().filter(|s| !s.is_empty()))
        .or_else(|| std::fs::read_to_string(a.data.join("link")).ok())
        .ok_or("No connection string. In MagiHost's menu choose AI 接入 > 新建接入, then pass it with --link, MAGI_LINK, or `magi-mcp save <link>`.")?;
    Link::parse(s.trim())
}

async fn stdio(host: Host) {
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();
    let writer = tokio::spawn(async move {
        let mut out = tokio::io::stdout();
        while let Some(line) = rx.recv().await {
            if out.write_all(line.as_bytes()).await.is_err() || out.write_all(b"\n").await.is_err() || out.flush().await.is_err() {
                break;
            }
        }
    });
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        if line.trim().is_empty() {
            continue;
        }
        // Each message on its own, so a long wait (run_task) does not hold up the others.
        let (host, tx) = (host.clone(), tx.clone());
        tokio::spawn(async move {
            if let Some(reply) = rpc::body(&host, &line).await {
                let _ = tx.send(reply.to_string());
            }
        });
    }
    drop(tx);
    let _ = tokio::time::timeout(std::time::Duration::from_secs(2), writer).await;
}

async fn run() -> Result<(), String> {
    let a = args()?;
    match a.cmd.as_str() {
        "help" => println!("{HELP}"),
        "save" => {
            let s = a.rest.first().ok_or("Usage: magi-mcp save <link>")?;
            Link::parse(s)?;
            let path = a.data.join("link");
            write_private(&path, s)?;
            println!("Saved to {}", path.display());
        }
        "setup" => {
            let app = a.rest.first().map(String::as_str).unwrap_or("all");
            println!("{}", setup::run(app, a.view, a.unlock && !a.view).await?);
        }
        "grant" => println!("{}", setup::grant(a.name.as_deref().unwrap_or("AI"), a.view, a.unlock && !a.view).await?),
        "revoke" => {
            let name = a.rest.first().ok_or("Usage: magi-mcp revoke <name>")?;
            println!("Revoked {} pass(es) named \"{name}\"", setup::revoke(name).await?);
        }
        "check" => {
            let host = Host::connect(link(&a)?, "magi-mcp check");
            host.ready().await?;
            let g = host.grant();
            println!("Connected to {} as \"{}\" ({}{})", host.host_name(), g["name"].as_str().unwrap_or(""), g["level"].as_str().unwrap_or(""), if g["unlock"] == true { ", may unlock" } else { "" });
            for d in host.devices() {
                println!("  {:<10} {:<8} {:<28} {} {}", d["id"].as_str().unwrap_or(""), d["kind"].as_str().unwrap_or(""), d["name"].as_str().unwrap_or(""), d["status"].as_str().unwrap_or(""), d["detail"].as_str().unwrap_or(""));
            }
        }
        "stdio" => stdio(Host::connect(link(&a)?, "magi-mcp")).await,
        "serve" => {
            let host = Host::connect(link(&a)?, if a.public.is_some() { "magi-mcp gateway" } else { "magi-mcp http" });
            http::serve(host, &a.listen, a.public, &a.data, a.pass).await?;
        }
        other => return Err(format!("Unknown command \"{other}\".\n\n{HELP}")),
    }
    Ok(())
}

#[tokio::main]
async fn main() {
    if let Err(e) = run().await {
        eprintln!("magi-mcp: {e}");
        std::process::exit(1);
    }
    std::process::exit(0);
}
