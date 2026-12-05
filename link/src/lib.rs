//! magilink — reach a MagiHost from anywhere, without accounts or VPNs.
//!
//! Built on iroh: each side is a QUIC endpoint identified by a public key. Connections go
//! peer-to-peer when NAT allows (hole punching) and fall back to n0's free public relays
//! otherwise; either way they are end-to-end encrypted to the host's key.
//!
//! The tunnel is a plain TCP forward, so the existing WebSocket protocol runs on top unchanged:
//! - host:   every incoming QUIC stream is piped to 127.0.0.1:<port> (MagiHost's server)
//! - client: a local 127.0.0.1:<random> listener; each TCP connection becomes a QUIC stream

use std::collections::HashMap;
use std::ffi::{c_char, CStr};
use std::str::FromStr;
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::time::Duration;

use iroh::endpoint::{presets, Connection, RecvStream, SendStream};
use iroh::{Endpoint, EndpointId, SecretKey};
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::runtime::Runtime;
use tokio::sync::Semaphore;

const ALPN: &[u8] = b"magicontrol/tunnel/1";
/// The host serves a handful of phones and AI clients; anything past this is not one of them.
const MAX_CONNECTIONS: usize = 32;
const MAX_STREAMS: usize = 32;

fn rt() -> &'static Runtime {
    static RT: OnceLock<Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("magilink")
            .build()
            .expect("tokio runtime")
    })
}

fn write_c(s: &str, out: *mut c_char, cap: usize) {
    if out.is_null() || cap == 0 {
        return;
    }
    let b = s.as_bytes();
    let n = b.len().min(cap - 1);
    unsafe {
        std::ptr::copy_nonoverlapping(b.as_ptr(), out as *mut u8, n);
        *out.add(n) = 0;
    }
}

/// Pipe a QUIC stream pair and a TCP stream in both directions until both sides finish.
async fn pipe(mut send: SendStream, recv: RecvStream, tcp: TcpStream) {
    let _ = tcp.set_nodelay(true);
    let (r, mut w) = tcp.into_split();
    // 64 KB buffers: a video key frame goes through in a few reads instead of dozens.
    let mut r = BufReader::with_capacity(64 * 1024, r);
    let mut recv = BufReader::with_capacity(64 * 1024, recv);
    let up = async {
        let _ = tokio::io::copy_buf(&mut r, &mut send).await;
        let _ = send.finish();
    };
    let down = async {
        let _ = tokio::io::copy_buf(&mut recv, &mut w).await;
        let _ = w.shutdown().await;
    };
    tokio::join!(up, down);
}

// MARK: - Key

/// Fill `out` with a fresh 32-byte secret key (store it; the host's ID derives from it).
#[no_mangle]
pub extern "C" fn ml_generate_key(out: *mut u8) {
    let k = SecretKey::generate().to_bytes();
    unsafe { std::ptr::copy_nonoverlapping(k.as_ptr(), out, 32) };
}

// MARK: - Host

static HOST: OnceLock<Endpoint> = OnceLock::new();

/// Start accepting tunnels and forward them to 127.0.0.1:`port`. Writes the endpoint ID (the
/// address phones dial) to `out_id`. Returns 0 on success; on failure writes the error instead.
#[no_mangle]
pub extern "C" fn ml_host_start(key: *const u8, port: u16, out_id: *mut c_char, cap: usize) -> i32 {
    if let Some(ep) = HOST.get() {
        write_c(&ep.id().to_string(), out_id, cap);
        return 0;
    }
    let mut kb = [0u8; 32];
    unsafe { std::ptr::copy_nonoverlapping(key, kb.as_mut_ptr(), 32) };
    let sk = SecretKey::from_bytes(&kb);
    let res = rt().block_on(async {
        Endpoint::builder(presets::N0).secret_key(sk).alpns(vec![ALPN.to_vec()]).bind().await
    });
    let ep = match res {
        Ok(ep) => ep,
        Err(e) => {
            write_c(&format!("{e:#}"), out_id, cap);
            return -1;
        }
    };
    let _ = HOST.set(ep.clone());
    write_c(&ep.id().to_string(), out_id, cap);
    rt().spawn(async move {
        let connections = Arc::new(Semaphore::new(MAX_CONNECTIONS));
        while let Some(incoming) = ep.accept().await {
            let Ok(slot) = connections.clone().try_acquire_owned() else {
                incoming.refuse();
                continue;
            };
            tokio::spawn(async move {
                let _slot = slot;
                let Ok(conn) = incoming.await else { return };
                let streams = Arc::new(Semaphore::new(MAX_STREAMS));
                while let Ok((send, recv)) = conn.accept_bi().await {
                    // Over the limit: dropping both halves resets the stream.
                    let Ok(stream) = streams.clone().try_acquire_owned() else { continue };
                    tokio::spawn(async move {
                        let _stream = stream;
                        if let Ok(tcp) = TcpStream::connect(("127.0.0.1", port)).await {
                            pipe(send, recv, tcp).await;
                        }
                    });
                }
            });
        }
    });
    0
}

/// 1 once the host has reached a relay (i.e. is dialable from anywhere), else 0.
#[no_mangle]
pub extern "C" fn ml_host_online() -> i32 {
    match HOST.get() {
        Some(ep) => rt().block_on(async {
            tokio::time::timeout(Duration::from_millis(1), ep.online()).await.is_ok() as i32
        }),
        None => 0,
    }
}

// MARK: - Client

struct Tunnel {
    port: u16,
    conn: tokio::sync::Mutex<Option<Connection>>,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        self.task.abort();
    }
}

static CLIENT: OnceLock<Endpoint> = OnceLock::new();

/// Tell the client endpoint the network changed (Wi-Fi ⇄ cellular, app back from background) so
/// it re-discovers paths right away instead of waiting for timeouts.
#[no_mangle]
pub extern "C" fn ml_network_change() {
    if let Some(ep) = CLIENT.get() {
        let ep = ep.clone();
        rt().spawn(async move { ep.network_change().await });
    }
}

fn client_ep() -> Result<Endpoint, String> {
    if let Some(ep) = CLIENT.get() {
        return Ok(ep.clone());
    }
    static INIT: Mutex<()> = Mutex::new(());
    let _g = INIT.lock().unwrap();
    if let Some(ep) = CLIENT.get() {
        return Ok(ep.clone());
    }
    let ep = rt().block_on(Endpoint::bind(presets::N0)).map_err(|e| format!("{e:#}"))?;
    Ok(CLIENT.get_or_init(|| ep).clone())
}

fn tunnels() -> &'static Mutex<HashMap<String, Arc<Tunnel>>> {
    static T: OnceLock<Mutex<HashMap<String, Arc<Tunnel>>>> = OnceLock::new();
    T.get_or_init(Default::default)
}

async fn get_conn(ep: &Endpoint, id: EndpointId, slot: &tokio::sync::Mutex<Option<Connection>>) -> anyhow::Result<Connection> {
    let mut g = slot.lock().await;
    if let Some(c) = g.as_ref() {
        if c.close_reason().is_none() {
            return Ok(c.clone());
        }
    }
    let c = tokio::time::timeout(Duration::from_secs(15), ep.connect(id, ALPN)).await??;
    *g = Some(c.clone());
    Ok(c)
}

/// Open (or reuse) a tunnel to host `remote_id`. Blocks until the host is actually reached
/// (up to ~15 s) and returns the local port to connect to, or -1 with the error in `err`.
#[no_mangle]
pub extern "C" fn ml_client_open(remote_id: *const c_char, err: *mut c_char, cap: usize) -> i32 {
    let id_s = unsafe { CStr::from_ptr(remote_id) }.to_string_lossy().trim().to_string();
    let id = match EndpointId::from_str(&id_s) {
        Ok(i) => i,
        Err(e) => {
            write_c(&format!("bad id: {e}"), err, cap);
            return -1;
        }
    };
    let ep = match client_ep() {
        Ok(e) => e,
        Err(e) => {
            write_c(&e, err, cap);
            return -1;
        }
    };
    let t = {
        let mut map = tunnels().lock().unwrap();
        if let Some(t) = map.get(&id_s).filter(|t| !t.task.is_finished()).cloned() {
            t
        } else {
            let std_l = match std::net::TcpListener::bind(("127.0.0.1", 0)) {
                Ok(l) => l,
                Err(e) => {
                    write_c(&e.to_string(), err, cap);
                    return -1;
                }
            };
            if let Err(e) = std_l.set_nonblocking(true) {
                write_c(&e.to_string(), err, cap);
                return -1;
            }
            let _guard = rt().enter();
            let listener = match TcpListener::from_std(std_l) {
                Ok(l) => l,
                Err(e) => {
                    write_c(&e.to_string(), err, cap);
                    return -1;
                }
            };
            let port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
            let t = Arc::new_cyclic(|weak: &Weak<Tunnel>| {
                let weak = weak.clone();
                let ep = ep.clone();
                let task = tokio::spawn(async move {
                    while let Ok((tcp, _)) = listener.accept().await {
                        let Some(t) = weak.upgrade() else { return };
                        let ep = ep.clone();
                        tokio::spawn(async move {
                            let Ok(conn) = get_conn(&ep, id, &t.conn).await else { return };
                            if let Ok((send, recv)) = conn.open_bi().await {
                                pipe(send, recv, tcp).await;
                            }
                        });
                    }
                });
                Tunnel { port, conn: tokio::sync::Mutex::new(None), task }
            });
            map.insert(id_s.clone(), t.clone());
            t
        }
    };
    match rt().block_on(get_conn(&ep, id, &t.conn)) {
        Ok(_) => t.port as i32,
        Err(e) => {
            write_c(&format!("{e:#}"), err, cap);
            -1
        }
    }
}

/// How the tunnel to `remote_id` currently travels: 0 = not connected, 1 = direct (P2P),
/// 2 = via relay. `rtt_ms` receives the selected path's round-trip time.
#[no_mangle]
pub extern "C" fn ml_client_path(remote_id: *const c_char, rtt_ms: *mut u32) -> i32 {
    let id_s = unsafe { CStr::from_ptr(remote_id) }.to_string_lossy().trim().to_string();
    let Some(t) = tunnels().lock().unwrap().get(&id_s).cloned() else { return 0 };
    let Ok(g) = t.conn.try_lock() else { return 0 };
    let Some(c) = g.as_ref() else { return 0 };
    if c.close_reason().is_some() {
        return 0;
    }
    let paths = c.paths();
    let Some(p) = paths.iter().find(|p| p.is_selected()) else { return 0 };
    if !rtt_ms.is_null() {
        unsafe { *rtt_ms = p.rtt().as_millis() as u32 };
    }
    if p.is_relay() { 2 } else { 1 }
}
