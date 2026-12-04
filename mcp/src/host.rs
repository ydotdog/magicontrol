//! The connection to a MagiHost. magi-mcp is one more client of the host's WebSocket protocol,
//! next to the phone app: it says hello with a grant token, gets the device list, sends input and
//! asks for screenshots. On the host's own machine it connects directly; anywhere else it goes
//! through the magilink tunnel, dialing the host by its ID.

use std::collections::HashMap;
use std::ffi::CString;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot, watch};
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::WebSocketStream;

/// Where the host is and the key to it: `magi:?t=<token>&p=<port>&n=<remote id>`.
#[derive(Clone)]
pub struct Link {
    pub token: String,
    pub port: u16,
    pub node: Option<String>,
}

fn unescape(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() && s.is_char_boundary(i + 1) && s.is_char_boundary(i + 3) {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(if b[i] == b'+' { b' ' } else { b[i] });
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

impl Link {
    pub fn parse(s: &str) -> Result<Link, String> {
        let s = s.trim().trim_matches(|c| c == '\'' || c == '"');
        let rest = s.strip_prefix("magi:").ok_or("the link must start with magi:")?;
        let rest = rest.trim_start_matches('/').trim_start_matches('?');
        let mut link = Link { token: String::new(), port: 7788, node: None };
        for pair in rest.split('&') {
            let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
            let v = unescape(v);
            match k {
                "t" => link.token = v,
                "p" => link.port = v.parse().map_err(|_| "bad port in the link")?,
                "n" if !v.is_empty() => link.node = Some(v),
                _ => {}
            }
        }
        if link.token.is_empty() {
            return Err("the link has no token".into());
        }
        Ok(link)
    }
}

/// An agent task running on the host, as far as we have heard about it.
#[derive(Clone, Default)]
pub struct TaskState {
    pub device: String,
    pub events: Vec<Value>,
    pub now: Option<String>,
    /// (status, text) once the task has ended.
    pub done: Option<(String, String)>,
    /// The host does not know this task (it restarted, or the task was never ours).
    pub gone: bool,
}

impl TaskState {
    fn last(&self) -> i64 {
        self.events.iter().filter_map(|e| e["n"].as_i64()).max().unwrap_or(0)
    }

    /// The question the task is waiting on, if any.
    pub fn open_ask(&self) -> Option<&Value> {
        if self.done.is_some() {
            return None;
        }
        let ask = self.events.iter().rev().find(|e| e["ev"] == "ask")?;
        let answered = self.events.iter().any(|e| e["ev"] == "answered" && e["req"] == ask["req"]);
        (!answered).then_some(ask)
    }
}

#[derive(Default)]
struct State {
    connected: bool,
    /// The device list has arrived since connecting.
    listed: bool,
    error: Option<String>,
    host: String,
    grant: Value,
    targets: Vec<Value>,
    pending: HashMap<u64, oneshot::Sender<Value>>,
    tasks: HashMap<String, TaskState>,
    /// Size of the screenshot the AI last saw of each device; its coordinates are pixels in it.
    seen: HashMap<String, (f64, f64)>,
    out: Option<mpsc::UnboundedSender<String>>,
}

struct Inner {
    link: Link,
    client: String,
    state: Mutex<State>,
    tick: watch::Sender<u64>,
    next: AtomicU64,
}

#[derive(Clone)]
pub struct Host {
    inner: Arc<Inner>,
}

type Ws = WebSocketStream<TcpStream>;

impl Host {
    pub fn connect(link: Link, client: &str) -> Host {
        let (tick, _) = watch::channel(0);
        let inner = Arc::new(Inner {
            link,
            client: client.to_string(),
            state: Mutex::new(State::default()),
            tick,
            next: AtomicU64::new(1),
        });
        let h = Host { inner };
        let me = h.clone();
        tokio::spawn(async move { me.run().await });
        h
    }

    fn bump(&self) {
        self.inner.tick.send_modify(|v| *v += 1);
    }

    /// Waits until something changed (a message arrived, the connection came or went), or `t` passed.
    pub async fn changed(&self, rx: &mut watch::Receiver<u64>, t: Duration) {
        let _ = tokio::time::timeout(t, rx.changed()).await;
    }

    pub fn watch(&self) -> watch::Receiver<u64> {
        self.inner.tick.subscribe()
    }

    async fn run(&self) {
        let mut delay = 1;
        loop {
            match self.dial().await {
                Ok(ws) => {
                    delay = 1;
                    self.serve(ws).await;
                    eprintln!("magi-mcp: connection to the host closed");
                }
                Err(e) => {
                    eprintln!("magi-mcp: cannot reach the host: {e}");
                    self.inner.state.lock().unwrap().error = Some(e);
                }
            }
            {
                let mut s = self.inner.state.lock().unwrap();
                s.connected = false;
s.listed = false;
                s.out = None;
                s.pending.clear();
            }
            self.bump();
            tokio::time::sleep(Duration::from_secs(delay)).await;
            delay = (delay * 2).min(15);
        }
    }

    /// Open a WebSocket on a local port and say hello; fails if what answers is not our host.
    async fn hello(&self, port: u16) -> Result<Ws, String> {
        let tcp = tokio::time::timeout(Duration::from_millis(1500), TcpStream::connect(("127.0.0.1", port)))
            .await
            .map_err(|_| "timed out".to_string())?
            .map_err(|e| e.to_string())?;
        let _ = tcp.set_nodelay(true);
        let mut cfg = WebSocketConfig::default();
        cfg.max_message_size = Some(96 << 20);
        cfg.max_frame_size = Some(96 << 20);
        let url = format!("ws://127.0.0.1:{port}/");
        let (mut ws, _) = tokio::time::timeout(
            Duration::from_secs(20),
            tokio_tungstenite::client_async_with_config(url, tcp, Some(cfg)),
        )
        .await
        .map_err(|_| "the host did not answer".to_string())?
        .map_err(|e| e.to_string())?;
        let hello = json!({"t": "hello", "token": self.inner.link.token, "client": self.inner.client});
        ws.send(Message::Text(hello.to_string().into())).await.map_err(|e| e.to_string())?;
        let first = tokio::time::timeout(Duration::from_secs(20), async {
            while let Some(m) = ws.next().await {
                if let Ok(Message::Text(t)) = m {
                    if let Ok(v) = serde_json::from_str::<Value>(t.as_str()) {
                        return Some(v);
                    }
                }
            }
            None
        })
        .await
        .map_err(|_| "the host did not answer".to_string())?
        .ok_or("the host closed the connection")?;
        if first["t"] == "error" {
            return Err("the host refused this link (it may have been revoked in the MagiHost menu)".into());
        }
        if first["t"] != "welcome" {
            return Err("unexpected answer from the host".into());
        }
        if let Some(want) = &self.inner.link.node {
            let got = first["node"].as_str().unwrap_or("");
            if !got.is_empty() && got != want {
                return Err("a different MagiHost answered".into());
            }
        }
        if first["version"].as_i64().unwrap_or(0) < 3 || first["grant"].is_null() {
            return Err("this MagiHost is too old for magi-mcp, or the link is a phone pairing code; update MagiHost and create a link under “AI 接入”".into());
        }
        let mut s = self.inner.state.lock().unwrap();
        s.host = first["host"].as_str().unwrap_or("Mac").to_string();
        s.grant = first["grant"].clone();
        Ok(ws)
    }

    async fn dial(&self) -> Result<Ws, String> {
        // On the host's own machine: straight to its port.
        let local = self.hello(self.inner.link.port).await;
        let node = match (&local, &self.inner.link.node) {
            (Ok(_), _) => return local,
            (Err(e), None) => return Err(format!("no MagiHost on this machine ({e}), and the link has no remote ID")),
            (Err(_), Some(n)) => n.clone(),
        };
        // Anywhere else: through the tunnel, by the host's ID.
        let (tx, rx) = oneshot::channel();
        std::thread::spawn(move || {
            let id = CString::new(node).unwrap_or_default();
            let mut err = vec![0u8; 512];
            let port = magilink::ml_client_open(id.as_ptr(), err.as_mut_ptr() as *mut _, err.len());
            let msg = String::from_utf8_lossy(&err).trim_end_matches('\0').to_string();
            let _ = tx.send(if port > 0 { Ok(port as u16) } else { Err(msg) });
        });
        let port = rx.await.map_err(|_| "tunnel failed".to_string())?.map_err(|e| format!("the host is not reachable ({e})"))?;
        self.hello(port).await
    }

    async fn serve(&self, ws: Ws) {
        let (mut sink, mut stream) = ws.split();
        let (tx, mut rx) = mpsc::unbounded_channel::<String>();
        let resume: Vec<(String, i64)> = {
            let mut s = self.inner.state.lock().unwrap();
            s.connected = true;
            s.error = None;
            s.out = Some(tx.clone());
            s.tasks.iter().filter(|(_, t)| t.done.is_none() && !t.gone).map(|(k, t)| (k.clone(), t.last())).collect()
        };
        // Catch up on tasks that kept running while we were away.
        for (id, after) in resume {
            let _ = tx.send(json!({"t": "agent", "op": "sync", "id": id, "after": after}).to_string());
        }
        self.bump();
        eprintln!("magi-mcp: connected to {}", self.host_name());
        let writer = tokio::spawn(async move {
            while let Some(m) = rx.recv().await {
                if sink.send(Message::Text(m.into())).await.is_err() {
                    break;
                }
            }
        });
        let mut ping = tokio::time::interval(Duration::from_secs(15));
        let mut quiet = 0;
        loop {
            tokio::select! {
                _ = ping.tick() => {
                    quiet += 1;
                    if quiet > 3 { break }
                    let _ = tx.send(json!({"t": "ping", "ts": 0}).to_string());
                }
                m = stream.next() => {
                    quiet = 0;
                    match m {
                        Some(Ok(Message::Text(t))) => {
                            if let Ok(v) = serde_json::from_str::<Value>(t.as_str()) { self.receive(v) }
                        }
                        Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
                        _ => {}
                    }
                }
            }
        }
        writer.abort();
    }

    fn receive(&self, v: Value) {
        let mut s = self.inner.state.lock().unwrap();
        if let Some(req) = v["req"].as_u64() {
            if let Some(tx) = s.pending.remove(&req) {
                let _ = tx.send(v);
                return;
            }
        }
        match v["t"].as_str().unwrap_or("") {
            "targets" => {
                s.targets = v["targets"].as_array().cloned().unwrap_or_default();
                s.listed = true;
            }
            "agent" => {
                let Some(id) = v["id"].as_str() else { return };
                let Some(t) = s.tasks.get_mut(id) else { return };
                match v["ev"].as_str().unwrap_or("") {
                    "now" => t.now = v["text"].as_str().map(str::to_string),
                    "gone" => t.gone = true,
                    ev => {
                        let n = v["n"].as_i64().unwrap_or(0);
                        if n <= t.last() {
                            return;
                        }
                        if ev == "done" {
                            t.now = None;
                            t.done = Some((
                                v["status"].as_str().unwrap_or("finished").to_string(),
                                v["text"].as_str().unwrap_or("").to_string(),
                            ));
                        }
                        t.events.push(v);
                    }
                }
            }
            _ => return,
        }
        drop(s);
        self.bump();
    }

    // MARK: what the tools use

    /// Waits for the connection (it is made in the background) and says why if there is none.
    pub async fn ready(&self) -> Result<(), String> {
        let mut rx = self.watch();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
        loop {
            {
                let s = self.inner.state.lock().unwrap();
                if s.connected && s.listed {
                    return Ok(());
                }
                if tokio::time::Instant::now() >= deadline {
                    return Err(format!("Not connected to MagiHost: {}", s.error.clone().unwrap_or_else(|| "still connecting".into())));
                }
            }
            self.changed(&mut rx, Duration::from_secs(1)).await;
        }
    }

    pub fn host_name(&self) -> String {
        self.inner.state.lock().unwrap().host.clone()
    }

    pub fn grant(&self) -> Value {
        self.inner.state.lock().unwrap().grant.clone()
    }

    pub fn devices(&self) -> Vec<Value> {
        self.inner.state.lock().unwrap().targets.clone()
    }

    pub fn send(&self, msg: Value) -> Result<(), String> {
        let s = self.inner.state.lock().unwrap();
        let out = s.out.as_ref().ok_or("Not connected to MagiHost.")?;
        out.send(msg.to_string()).map_err(|_| "Not connected to MagiHost.".to_string())
    }

    /// Sends a message that the host answers (it echoes "req") and waits for the answer.
    pub async fn request(&self, mut msg: Value, timeout: Duration) -> Result<Value, String> {
        let req = self.inner.next.fetch_add(1, Ordering::Relaxed);
        msg["req"] = json!(req);
        let (tx, rx) = oneshot::channel();
        self.inner.state.lock().unwrap().pending.insert(req, tx);
        if let Err(e) = self.send(msg) {
            self.inner.state.lock().unwrap().pending.remove(&req);
            return Err(e);
        }
        let v = match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(v)) => v,
            Ok(Err(_)) => return Err("The connection to MagiHost dropped.".into()),
            Err(_) => {
                self.inner.state.lock().unwrap().pending.remove(&req);
                return Err("MagiHost did not answer in time.".into());
            }
        };
        if v["t"] == "error" {
            return Err(v["msg"].as_str().unwrap_or("refused").to_string());
        }
        Ok(v)
    }

    pub async fn input(&self, device: &str, e: Value) -> Result<(), String> {
        self.request(json!({"t": "input", "target": device, "e": e}), Duration::from_secs(10)).await.map(|_| ())
    }

    /// Input in the middle of a gesture: no answer awaited, so the timing stays even.
    pub fn input_now(&self, device: &str, e: Value) -> Result<(), String> {
        self.send(json!({"t": "input", "target": device, "e": e}))
    }

    /// A JPEG of the screen (base64), at most `max` on its long edge, and its size.
    pub async fn shot(&self, device: &str, max: u32) -> Result<(String, f64, f64), String> {
        let v = self.request(json!({"t": "shot", "target": device, "max": max}), Duration::from_secs(40)).await?;
        if let Some(e) = v["error"].as_str() {
            return Err(format!("Screenshot failed: {e}"));
        }
        let (Some(data), Some(w), Some(h)) = (v["data"].as_str(), v["w"].as_f64(), v["h"].as_f64()) else {
            return Err("Screenshot failed: unexpected answer from MagiHost.".into());
        };
        self.inner.state.lock().unwrap().seen.insert(device.to_string(), (w, h));
        Ok((data.to_string(), w, h))
    }

    pub fn seen(&self, device: &str) -> Option<(f64, f64)> {
        self.inner.state.lock().unwrap().seen.get(device).copied()
    }

    // MARK: agent tasks

    pub fn task(&self, id: &str) -> Option<TaskState> {
        self.inner.state.lock().unwrap().tasks.get(id).cloned()
    }

    /// Start a task, or continue one with a follow-up.
    pub fn start_task(&self, id: &str, device: &str, model: &str, text: &str) -> Result<(), String> {
        {
            let mut s = self.inner.state.lock().unwrap();
            let t = s.tasks.entry(id.to_string()).or_default();
            if t.device.is_empty() {
                t.device = device.to_string();
            }
            t.done = None;
        }
        self.send(json!({"t": "agent", "op": "start", "id": id, "target": device, "model": model, "text": text}))
    }

    /// A task we have no memory of (magi-mcp restarted): ask the host to replay it.
    pub fn recall_task(&self, id: &str) -> Result<(), String> {
        self.inner.state.lock().unwrap().tasks.entry(id.to_string()).or_default();
        self.send(json!({"t": "agent", "op": "sync", "id": id, "after": 0}))
    }

    pub fn forget_task(&self, id: &str) {
        self.inner.state.lock().unwrap().tasks.remove(id);
    }

    pub fn task_op(&self, msg: Value) -> Result<(), String> {
        self.send(msg)
    }
}
