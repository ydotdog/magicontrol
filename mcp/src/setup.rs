//! One-step setup on the Mac that runs MagiHost: ask the host for a pass of its own for an AI app and
//! write that app's configuration, so the owner never handles a connection string.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio_tungstenite::tungstenite::Message;

/// (key, name shown to the owner)
pub const APPS: [(&str, &str); 4] = [("claude-code", "Claude Code"), ("claude-desktop", "Claude 桌面版"), ("codex", "Codex"), ("cursor", "Cursor")];

const SERVER: &str = "magicontrol";

fn home() -> PathBuf {
    PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into()))
}

/// The host's own configuration: only readable by the owner of this Mac, which is what makes this allowed.
fn owner() -> Result<(String, u16), String> {
    let path = std::env::var("MAGI_HOST_CONFIG").map(PathBuf::from).unwrap_or_else(|_| home().join("Library/Application Support/MagiControl/config.json"));
    let text = std::fs::read_to_string(&path).map_err(|_| "这台电脑上没有找到 MagiHost 的配置。请在运行 MagiHost 的那台 Mac 上操作。".to_string())?;
    let v: Value = serde_json::from_str(&text).map_err(|_| "MagiHost 的配置读不出来。".to_string())?;
    let token = v["token"].as_str().filter(|s| !s.is_empty()).ok_or("MagiHost 的配置里没有配对码。")?.to_string();
    Ok((token, v["port"].as_u64().unwrap_or(7788) as u16))
}

/// Ask the running host for a new pass; returns its connection string.
/// A pass with the same name is replaced, so setting an app up twice leaves one pass, not two.
pub async fn grant(name: &str, view: bool, unlock: bool) -> Result<String, String> {
    let v = ask(json!({"t": "grant", "op": "create", "req": 1, "name": name, "level": if view { "view" } else { "control" }, "unlock": unlock, "replace": true})).await?;
    v["link"].as_str().filter(|s| !s.is_empty()).map(String::from).ok_or("MagiHost 没有给出连接串。".into())
}

/// Take back every pass with this name; says how many there were.
pub async fn revoke(name: &str) -> Result<u64, String> {
    Ok(ask(json!({"t": "grant", "op": "revoke", "req": 1, "name": name})).await?["revoked"].as_u64().unwrap_or(0))
}

async fn ask(request: Value) -> Result<Value, String> {
    let (token, port) = owner()?;
    let down = "MagiHost 没有在运行，请先打开它。";
    let (mut ws, _) = tokio::time::timeout(Duration::from_secs(5), tokio_tungstenite::connect_async(format!("ws://127.0.0.1:{port}/")))
        .await
        .map_err(|_| down.to_string())?
        .map_err(|_| down.to_string())?;
    let send = |v: Value| Message::Text(v.to_string().into());
    ws.send(send(json!({"t": "hello", "token": token, "client": "magi-mcp setup"}))).await.map_err(|e| e.to_string())?;
    ws.send(send(request)).await.map_err(|e| e.to_string())?;
    let answer = tokio::time::timeout(Duration::from_secs(8), async {
        while let Some(Ok(m)) = ws.next().await {
            let Message::Text(t) = m else { continue };
            let Ok(v) = serde_json::from_str::<Value>(t.as_str()) else { continue };
            match v["t"].as_str() {
                Some("grant") => return Ok(v),
                Some("error") => return Err(v["msg"].as_str().unwrap_or("MagiHost 拒绝了请求").to_string()),
                Some("welcome") if v["version"].as_i64().unwrap_or(0) < 4 => return Err("这个 MagiHost 版本太旧，请更新后再试。".to_string()),
                _ => {}
            }
        }
        Err("MagiHost 断开了连接。".to_string())
    })
    .await
    .map_err(|_| "MagiHost 没有回应（可能版本太旧）。".to_string())??;
    let _ = ws.close(None).await;
    Ok(answer)
}

fn write(path: &Path, text: &str) -> Result<(), String> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let tmp = path.with_extension("magi-tmp");
    let mut f = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&tmp).map_err(|e| e.to_string())?;
    f.write_all(text.as_bytes()).map_err(|e| e.to_string())?;
    drop(f);
    std::fs::rename(&tmp, path).map_err(|e| e.to_string())
}

/// {"mcpServers": {"magicontrol": {...}}} in a JSON settings file, leaving everything else as it is.
fn json_config(path: &Path, bin: &str, link: &str) -> Result<(), String> {
    let mut doc = match std::fs::read_to_string(path) {
        Ok(t) if !t.trim().is_empty() => serde_json::from_str::<Value>(&t).map_err(|_| format!("{} 不是有效的 JSON，没有改动它。", path.display()))?,
        _ => json!({}),
    };
    if !doc.is_object() {
        return Err(format!("{} 的格式不认识，没有改动它。", path.display()));
    }
    if !doc["mcpServers"].is_object() {
        doc["mcpServers"] = json!({});
    }
    doc["mcpServers"][SERVER] = json!({"command": bin, "args": [], "env": {"MAGI_LINK": link}});
    write(path, &(serde_json::to_string_pretty(&doc).unwrap_or_default() + "\n"))
}

/// The [mcp_servers.magicontrol] table of Codex's config.toml, leaving the rest of the file as it is.
fn toml_config(path: &Path, bin: &str, link: &str) -> Result<(), String> {
    let old = std::fs::read_to_string(path).unwrap_or_default();
    let mut out: Vec<&str> = Vec::new();
    let mut skipping = false;
    for line in old.lines() {
        let t = line.trim();
        if t.starts_with('[') {
            let name = t.trim_matches(|c| c == '[' || c == ']').trim();
            skipping = name == format!("mcp_servers.{SERVER}") || name.starts_with(&format!("mcp_servers.{SERVER}."));
        }
        if !skipping {
            out.push(line);
        }
    }
    while out.last().map(|l| l.trim().is_empty()) == Some(true) {
        out.pop();
    }
    let esc = |s: &str| s.replace('\\', "\\\\").replace('"', "\\\"");
    let mut text = out.join("\n");
    if !text.is_empty() {
        text += "\n\n";
    }
    text += &format!("[mcp_servers.{SERVER}]\ncommand = \"{}\"\nenv = {{ MAGI_LINK = \"{}\" }}\n", esc(bin), esc(link));
    write(path, &text)
}

fn find_claude() -> Option<PathBuf> {
    let h = home();
    let known = [h.join(".local/bin/claude"), h.join(".claude/local/claude"), PathBuf::from("/opt/homebrew/bin/claude"), PathBuf::from("/usr/local/bin/claude")];
    if let Some(p) = known.into_iter().find(|p| p.exists()) {
        return Some(p);
    }
    // Wherever the owner's shell finds it (a menu bar app does not inherit the shell's PATH).
    let out = Command::new("/bin/zsh").args(["-lc", "command -v claude"]).output().ok()?;
    let p = PathBuf::from(String::from_utf8_lossy(&out.stdout).trim());
    (p.is_absolute() && p.exists()).then_some(p)
}

fn claude_code(bin: &str, link: &str) -> Result<(), String> {
    let claude = find_claude().ok_or("没有找到 Claude Code（claude 命令）。")?;
    let path = format!(
        "{}:{}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
        claude.parent().map(|p| p.display().to_string()).unwrap_or_default(),
        home().display()
    );
    // No terminal behind it (it must never wait for a keypress), and not for ever.
    let run = |args: &[&str]| -> std::io::Result<std::process::Output> {
        let mut child = Command::new(&claude)
            .args(args)
            .env("PATH", &path)
            .current_dir(home())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()?;
        let started = std::time::Instant::now();
        while child.try_wait()?.is_none() {
            if started.elapsed() > Duration::from_secs(25) {
                let _ = child.kill();
                let _ = child.wait();
                return Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "claude 没有回应"));
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        child.wait_with_output()
    };
    let _ = run(&["mcp", "remove", "--scope", "user", SERVER]);
    let out = run(&["mcp", "add", "--scope", "user", SERVER, "-e", &format!("MAGI_LINK={link}"), "--", bin]).map_err(|e| format!("运行 claude 失败：{e}"))?;
    if !out.status.success() {
        let why = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(format!("Claude Code 没有接受这个配置：{}", if why.is_empty() { String::from_utf8_lossy(&out.stdout).trim().to_string() } else { why }));
    }
    Ok(())
}

fn installed(app: &str) -> bool {
    let h = home();
    match app {
        "claude-code" => find_claude().is_some(),
        "claude-desktop" => h.join("Library/Application Support/Claude").is_dir(),
        "codex" => h.join(".codex").is_dir(),
        "cursor" => h.join(".cursor").is_dir(),
        _ => false,
    }
}

async fn one(app: &str, title: &str, view: bool, unlock: bool) -> Result<String, String> {
    if !installed(app) {
        return Err(format!("这台 Mac 上没有找到 {title}。"));
    }
    let bin = std::env::current_exe().map_err(|e| e.to_string())?.display().to_string();
    let link = grant(title, view, unlock).await?;
    let h = home();
    let then = match app {
        "claude-code" => {
            claude_code(&bin, &link)?;
            "新开一个 Claude Code 会话就能用"
        }
        "claude-desktop" => {
            json_config(&h.join("Library/Application Support/Claude/claude_desktop_config.json"), &bin, &link)?;
            "退出并重新打开 Claude 后生效"
        }
        "codex" => {
            toml_config(&h.join(".codex/config.toml"), &bin, &link)?;
            "新开一个 Codex 会话就能用"
        }
        _ => {
            json_config(&h.join(".cursor/mcp.json"), &bin, &link)?;
            "回到 Cursor 就能用（设置 › MCP 里可以看到 magicontrol）"
        }
    };
    Ok(format!("{title} 已接入：{then}。"))
}

/// `app`: one of APPS, or "all" for every AI app found on this Mac.
pub async fn run(app: &str, view: bool, unlock: bool) -> Result<String, String> {
    if app == "all" {
        let mut lines = Vec::new();
        for (key, title) in APPS {
            if installed(key) {
                lines.push(one(key, title, view, unlock).await.unwrap_or_else(|e| format!("{title}：{e}")));
            }
        }
        if lines.is_empty() {
            return Err("这台 Mac 上没有找到可以接入的 AI 应用（Claude Code、Claude 桌面版、Codex、Cursor）。".into());
        }
        return Ok(lines.join("\n"));
    }
    let Some((key, title)) = APPS.iter().find(|(k, _)| *k == app) else {
        return Err(format!("不认识 \"{app}\"。可以是：{}，或 all。", APPS.map(|(k, _)| k).join("、")));
    };
    one(key, title, view, unlock).await
}
