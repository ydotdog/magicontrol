//! Sign-in for the gateway. Cloud AIs (Claude, ChatGPT) reach us from their own servers and can only
//! hold an OAuth token, so this is a small OAuth 2.1 server with exactly one account: the owner, who
//! proves who they are with the passphrase of this gateway.
//!
//! Authorization code + PKCE (S256) only, public clients, rotating refresh tokens. Clients are either
//! registered on the fly (/register) or named by a metadata URL (client_id is an https URL).

use std::collections::HashMap;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use axum::extract::{Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Form, Router};
use base64::Engine;
use rand::RngCore;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use url::Url;

use crate::http::App;

const ACCESS_TTL: u64 = 3600;
const REFRESH_TTL: u64 = 60 * 86400;
const CODE_TTL: u64 = 300;
const MAX_CLIENTS: usize = 200;
const MAX_FAILS: u32 = 5;
const LOCK_SECS: u64 = 900;

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn random(bytes: usize) -> String {
    let mut b = vec![0u8; bytes];
    rand::rngs::OsRng.fill_bytes(&mut b);
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(b)
}

fn hash(s: &str) -> String {
    Sha256::digest(s.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

fn same(a: &str, b: &str) -> bool {
    let (a, b) = (Sha256::digest(a.as_bytes()), Sha256::digest(b.as_bytes()));
    a.iter().zip(b.iter()).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn esc(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;").replace('\'', "&#39;")
}

#[derive(Clone)]
struct Client {
    name: String,
    redirects: Vec<String>,
}

struct Code {
    client: String,
    redirect: String,
    challenge: String,
    expires: u64,
}

struct St {
    /// What is kept on disk: {"clients": {id: {name, redirect_uris, created}}, "tokens": [...]}.
    store: Value,
    codes: HashMap<String, Code>,
    fetched: HashMap<String, (Client, u64)>,
    fails: u32,
    locked_until: u64,
}

pub struct OAuth {
    pub public: String,
    file: PathBuf,
    pass: String,
    st: Mutex<St>,
}

impl OAuth {
    pub fn new(public: String, data: &Path, pass: Option<String>) -> Result<OAuth, String> {
        let pass = match pass {
            Some(p) => p,
            None => {
                let path = data.join("passphrase");
                match std::fs::read_to_string(&path) {
                    Ok(p) => p.trim().to_string(),
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                        let p = random(15);
                        crate::write_private(&path, &p)?;
                        eprintln!("magi-mcp: sign-in passphrase created and saved to {} (you type it when an AI asks to connect)", path.display());
                        p
                    }
                    Err(e) => return Err(format!("Cannot read {}: {e}", path.display())),
                }
            }
        };
        if pass.chars().count() < 10 {
            return Err("The passphrase must be at least 10 characters.".into());
        }
        let file = data.join("oauth.json");
        let store: Value = match std::fs::read_to_string(&file) {
            Ok(s) => serde_json::from_str(&s).map_err(|e| format!("Invalid {}: {e}", file.display()))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => json!({"clients": {}, "tokens": []}),
            Err(e) => return Err(format!("Cannot read {}: {e}", file.display())),
        };
        if !store["clients"].is_object() || !store["tokens"].is_array() {
            return Err(format!("Invalid OAuth store in {}", file.display()));
        }
        Ok(OAuth { public, file, pass, st: Mutex::new(St { store, codes: HashMap::new(), fetched: HashMap::new(), fails: 0, locked_until: 0 }) })
    }

    fn commit(&self, st: &mut St, mut next: Value) -> Result<(), String> {
        let t = now();
        if let Some(a) = next["tokens"].as_array_mut() {
            a.retain(|k| k["refresh_exp"].as_u64().unwrap_or(0) > t);
        }
        let body = serde_json::to_string_pretty(&next).map_err(|e| {
            let msg = format!("cannot serialize {}: {e}", self.file.display());
            eprintln!("magi-mcp: {msg}");
            msg
        })?;
        crate::write_private(&self.file, &body).map_err(|e| {
            eprintln!("magi-mcp: cannot save {}: {e}", self.file.display());
            e
        })?;
        st.store = next;
        Ok(())
    }

    /// Is this a token we handed out and that is still good?
    pub fn check(&self, bearer: &str) -> bool {
        if bearer.is_empty() {
            return false;
        }
        let h = hash(bearer);
        let st = self.st.lock().unwrap();
        let t = now();
        st.store["tokens"].as_array().map(|a| a.iter().any(|k| k["access"] == h.as_str() && k["access_exp"].as_u64().unwrap_or(0) > t)).unwrap_or(false)
    }

    fn issue(&self, st: &mut St, client: &str, replace_idx: Option<usize>) -> Result<Value, String> {
        let (access, refresh) = (random(32), random(32));
        let t = now();
        let mut next = st.store.clone();
        let a = next["tokens"].as_array_mut().ok_or_else(|| "invalid token store".to_string())?;
        if let Some(i) = replace_idx {
            a.remove(i);
        }
        a.push(json!({"client": client, "access": hash(&access), "access_exp": t + ACCESS_TTL, "refresh": hash(&refresh), "refresh_exp": t + REFRESH_TTL, "created": t}));
        self.commit(st, next)?;
        Ok(json!({"access_token": access, "token_type": "Bearer", "expires_in": ACCESS_TTL, "refresh_token": refresh, "scope": "devices"}))
    }

    async fn client(&self, id: &str) -> Result<Client, String> {
        {
            let st = self.st.lock().unwrap();
            if let Some(c) = st.store["clients"].get(id) {
                return Ok(Client {
                    name: c["name"].as_str().unwrap_or("").to_string(),
                    redirects: c["redirect_uris"].as_array().map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect()).unwrap_or_default(),
                });
            }
            if let Some((c, until)) = st.fetched.get(id) {
                if *until > now() {
                    return Ok(c.clone());
                }
            }
        }
        if !id.starts_with("https://") {
            return Err("Unknown client.".into());
        }
        let c = fetch_client(id).await?;
        let mut st = self.st.lock().unwrap();
        if st.fetched.len() > 100 {
            st.fetched.clear();
        }
        st.fetched.insert(id.to_string(), (c.clone(), now() + 600));
        Ok(c)
    }

    /// Checks an authorization request; what comes back is safe to show and to redirect to.
    async fn request(&self, p: &HashMap<String, String>) -> Result<(Client, String), String> {
        let get = |k: &str| p.get(k).map(String::as_str).unwrap_or("");
        let client = self.client(get("client_id")).await?;
        let redirect = get("redirect_uri");
        if !client.redirects.iter().any(|r| redirect_matches(r, redirect)) {
            return Err("This redirect address is not registered for the client.".into());
        }
        if get("response_type") != "code" {
            return Err("Only response_type=code is supported.".into());
        }
        if get("code_challenge").len() < 43 || get("code_challenge_method") != "S256" {
            return Err("PKCE with S256 is required.".into());
        }
        Ok((client, redirect.to_string()))
    }
}

fn loopback(u: &Url) -> bool {
    u.scheme() == "http" && matches!(u.host_str(), Some("127.0.0.1") | Some("localhost") | Some("[::1]"))
}

fn redirect_ok(s: &str) -> bool {
    match Url::parse(s) {
        Ok(u) => u.fragment().is_none() && (u.scheme() == "https" || loopback(&u)),
        // Apps on a computer or phone may use their own scheme.
        Err(_) => false,
    }
}

/// Exact match; on this-computer addresses the port may differ (apps pick a free one each time).
fn redirect_matches(registered: &str, given: &str) -> bool {
    if registered == given {
        return !given.is_empty();
    }
    match (Url::parse(registered), Url::parse(given)) {
        (Ok(a), Ok(b)) => loopback(&a) && loopback(&b) && a.host_str() == b.host_str() && a.path() == b.path() && a.query() == b.query(),
        _ => false,
    }
}

fn public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => {
            let o = v.octets();
            !(v.is_private() || v.is_loopback() || v.is_link_local() || v.is_unspecified() || v.is_broadcast() || v.is_multicast()
                || o[0] == 0 || (o[0] == 100 && (64..128).contains(&o[1])) || o[0] >= 240 || (o[0] == 198 && (o[1] == 18 || o[1] == 19)))
        }
        IpAddr::V6(v) => {
            if let Some(m) = v.to_ipv4_mapped() {
                return public_ip(IpAddr::V4(m));
            }
            let s = v.segments();
            !(v.is_loopback() || v.is_unspecified() || v.is_multicast() || (s[0] & 0xfe00) == 0xfc00 || (s[0] & 0xffc0) == 0xfe80)
        }
    }
}

/// A client that names itself by a URL: fetch its metadata document, without letting the URL point us
/// at something inside our own network.
async fn fetch_client(id: &str) -> Result<Client, String> {
    let bad = "Cannot read the client's metadata document.";
    let u = Url::parse(id).map_err(|_| bad)?;
    let host = u.host_str().ok_or(bad)?.to_string();
    if u.scheme() != "https" || u.path() == "/" || u.fragment().is_some() || !u.username().is_empty() {
        return Err(bad.into());
    }
    let port = u.port().unwrap_or(443);
    let addrs: Vec<_> = tokio::net::lookup_host((host.as_str(), port)).await.map_err(|_| bad)?.collect();
    let addr = *addrs.first().ok_or(bad)?;
    if !addrs.iter().all(|a| public_ip(a.ip())) {
        return Err(bad.into());
    }
    let http = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(6))
        .resolve(&host, addr)
        .build()
        .map_err(|_| bad)?;
    let mut resp = http.get(u.as_str()).header("Accept", "application/json").send().await.map_err(|_| bad)?;
    if !resp.status().is_success() {
        return Err(bad.into());
    }
    let mut body = Vec::new();
    while let Some(chunk) = resp.chunk().await.map_err(|_| bad)? {
        body.extend_from_slice(&chunk);
        if body.len() > 64 * 1024 {
            return Err(bad.into());
        }
    }
    let doc: Value = serde_json::from_slice(&body).map_err(|_| bad)?;
    if doc["client_id"] != id {
        return Err("The client's metadata document names a different client.".into());
    }
    let redirects: Vec<String> = doc["redirect_uris"].as_array().map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).filter(|r| redirect_ok(r)).collect()).unwrap_or_default();
    if redirects.is_empty() {
        return Err(bad.into());
    }
    Ok(Client { name: doc["client_name"].as_str().unwrap_or("").chars().take(80).collect(), redirects })
}

fn reply(status: StatusCode, v: Value) -> Response {
    (status, [(header::CONTENT_TYPE, "application/json"), (header::CACHE_CONTROL, "no-store")], v.to_string()).into_response()
}

fn oauth_error(code: &str, text: &str) -> Response {
    reply(StatusCode::BAD_REQUEST, json!({"error": code, "error_description": text}))
}

fn page(status: StatusCode, body: String) -> Response {
    let html = format!(
        "<!doctype html><html lang=\"zh\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>MagiControl</title><style>\
body{{font:16px/1.55 -apple-system,system-ui,sans-serif;margin:0;padding:24px;background:#f5f5f7;color:#1d1d1f}}\
main{{max-width:420px;margin:6vh auto;background:#fff;border-radius:16px;padding:28px;box-shadow:0 1px 3px rgba(0,0,0,.08)}}\
h1{{font-size:21px;margin:0 0 12px}}p{{margin:10px 0}}.dim{{color:#6e6e73;font-size:14px;word-break:break-all}}.bad{{color:#c00}}\
input{{width:100%;box-sizing:border-box;font:inherit;padding:11px 12px;border:1px solid #c7c7cc;border-radius:10px;margin:8px 0 16px}}\
button{{font:inherit;font-weight:600;padding:11px 18px;border-radius:10px;border:0;cursor:pointer}}\
.go{{background:#0071e3;color:#fff}}.no{{background:#e8e8ed;color:#1d1d1f;margin-left:8px}}\
@media(prefers-color-scheme:dark){{body{{background:#000;color:#f5f5f7}}main{{background:#1c1c1e}}input{{background:#2c2c2e;color:#fff;border-color:#48484a}}.no{{background:#3a3a3c;color:#fff}}.dim{{color:#98989d}}}}\
</style></head><body><main>{body}</main></body></html>"
    );
    (
        status,
        [
            (header::CONTENT_TYPE, "text/html; charset=utf-8"),
            (header::CACHE_CONTROL, "no-store"),
            (header::X_FRAME_OPTIONS, "DENY"),
            (header::CONTENT_SECURITY_POLICY, "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'"),
            (header::REFERRER_POLICY, "no-referrer"),
        ],
        html,
    )
        .into_response()
}

fn problem(text: &str) -> Response {
    page(StatusCode::BAD_REQUEST, format!("<h1>无法继续</h1><p>{}</p>", esc(text)))
}

const KEPT: [&str; 8] = ["response_type", "client_id", "redirect_uri", "code_challenge", "code_challenge_method", "state", "scope", "resource"];

fn consent(app: &App, p: &HashMap<String, String>, client: &Client, redirect: &str, wrong: Option<&str>) -> Response {
    let hidden: String = KEPT.iter().filter_map(|k| p.get(*k).map(|v| format!("<input type=\"hidden\" name=\"{k}\" value=\"{}\">", esc(v)))).collect();
    let name = if client.name.is_empty() { "一个 AI 应用" } else { client.name.as_str() };
    let to = Url::parse(redirect).ok().and_then(|u| u.host_str().map(String::from)).unwrap_or_default();
    let devices = app.host.devices().len();
    let on = if devices > 0 { format!("“{}”上的 {devices} 台设备", esc(&app.host.host_name())) } else { "你的设备".to_string() };
    page(
        if wrong.is_some() { StatusCode::UNAUTHORIZED } else { StatusCode::OK },
        format!(
            "<h1>允许 {} 操作你的设备？</h1>\
<p>同意后，它可以查看并操作{on}：看屏幕、点按、输入，以及把任务交给设备上的 Agent。</p>\
<p class=\"dim\">应用：{}<br>完成后回到：{}</p>{}\
<form method=\"post\" action=\"authorize\">{hidden}\
<label for=\"p\">接入口令</label><input id=\"p\" name=\"passphrase\" type=\"password\" autocomplete=\"current-password\" autofocus required>\
<button class=\"go\" name=\"action\" value=\"allow\">允许</button><button class=\"no\" name=\"action\" value=\"deny\" formnovalidate>拒绝</button></form>\
<p class=\"dim\">口令是启动 magi-mcp 网关时设定或生成的那一个。随时可以在网关上删除 oauth.json 来收回全部授权。</p>",
            esc(name),
            esc(p.get("client_id").map(String::as_str).unwrap_or("")),
            esc(&to),
            wrong.map(|w| format!("<p class=\"bad\">{}</p>", esc(w))).unwrap_or_default(),
        ),
    )
}

async fn authorize_page(State(app): State<Arc<App>>, Query(p): Query<HashMap<String, String>>) -> Response {
    let Some(o) = &app.oauth else { return StatusCode::NOT_FOUND.into_response() };
    match o.request(&p).await {
        Ok((client, redirect)) => consent(&app, &p, &client, &redirect, None),
        Err(e) => problem(&e),
    }
}

fn back(redirect: &str, pairs: &[(&str, &str)]) -> Response {
    let Ok(mut u) = Url::parse(redirect) else { return problem("Bad redirect address.") };
    {
        let mut q = u.query_pairs_mut();
        for (k, v) in pairs {
            if !v.is_empty() {
                q.append_pair(k, v);
            }
        }
    }
    (StatusCode::SEE_OTHER, [(header::LOCATION, u.to_string()), (header::CACHE_CONTROL, "no-store".to_string())]).into_response()
}

/// Was this form sent by our own sign-in page? Browsers name the sending site on every cross-site
/// POST, so another site cannot burn the passphrase attempts and lock the owner out.
fn own_form(public: &str, h: &HeaderMap) -> bool {
    let text = |k: &str| h.get(k).and_then(|v| v.to_str().ok());
    if matches!(text("sec-fetch-site"), Some(s) if s != "same-origin" && s != "none") {
        return false;
    }
    match text("origin") {
        None => true,
        Some(origin) => match (Url::parse(origin), Url::parse(public)) {
            (Ok(a), Ok(b)) => a.origin() == b.origin(),
            _ => false,
        },
    }
}

async fn authorize(State(app): State<Arc<App>>, headers: HeaderMap, Form(p): Form<HashMap<String, String>>) -> Response {
    let Some(o) = &app.oauth else { return StatusCode::NOT_FOUND.into_response() };
    if !own_form(&o.public, &headers) {
        return problem("This sign-in form was sent from another site. Open the sign-in page again.");
    }
    let (client, redirect) = match o.request(&p).await {
        Ok(v) => v,
        Err(e) => return problem(&e),
    };
    let get = |k: &str| p.get(k).map(String::as_str).unwrap_or("");
    if get("action") != "allow" {
        return back(&redirect, &[("error", "access_denied"), ("state", get("state")), ("iss", &o.public)]);
    }
    let code = {
        let mut st = o.st.lock().unwrap();
        let t = now();
        if st.locked_until > t {
            let mins = (st.locked_until - t) / 60 + 1;
            drop(st);
            return consent(&app, &p, &client, &redirect, Some(&format!("口令输错次数太多，请 {mins} 分钟后再试。")));
        }
        if !same(get("passphrase"), &o.pass) {
            st.fails += 1;
            if st.fails >= MAX_FAILS {
                st.fails = 0;
                st.locked_until = t + LOCK_SECS;
                eprintln!("magi-mcp: too many wrong passphrases; sign-in is locked for {} minutes", LOCK_SECS / 60);
            }
            drop(st);
            return consent(&app, &p, &client, &redirect, Some("口令不对。"));
        }
        st.fails = 0;
        st.codes.retain(|_, c| c.expires > t);
        let code = random(32);
        st.codes.insert(hash(&code), Code { client: get("client_id").to_string(), redirect: redirect.clone(), challenge: get("code_challenge").to_string(), expires: t + CODE_TTL });
        code
    };
    eprintln!("magi-mcp: access approved for {}", if client.name.is_empty() { get("client_id") } else { &client.name });
    back(&redirect, &[("code", &code), ("state", get("state")), ("iss", &o.public)])
}

async fn token(State(app): State<Arc<App>>, Form(p): Form<HashMap<String, String>>) -> Response {
    let Some(o) = &app.oauth else { return StatusCode::NOT_FOUND.into_response() };
    let get = |k: &str| p.get(k).map(String::as_str).unwrap_or("");
    let mut st = o.st.lock().unwrap();
    let t = now();
    match get("grant_type") {
        "authorization_code" => {
            // A code works once, whatever comes of it.
            let Some(c) = st.codes.remove(&hash(get("code"))) else {
                return oauth_error("invalid_grant", "Unknown or used code.");
            };
            let proof = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(Sha256::digest(get("code_verifier").as_bytes()));
            if c.expires <= t || c.client != get("client_id") || c.redirect != get("redirect_uri") || !same(&proof, &c.challenge) {
                return oauth_error("invalid_grant", "The code does not match this request.");
            }
            match o.issue(&mut st, &c.client, None) {
                Ok(out) => reply(StatusCode::OK, out),
                Err(_) => reply(StatusCode::INTERNAL_SERVER_ERROR, json!({"error": "server_error", "error_description": "Failed to save token."})),
            }
        }
        "refresh_token" => {
            let h = hash(get("refresh_token"));
            let found = st.store["tokens"].as_array().and_then(|a| a.iter().position(|k| k["refresh"] == h.as_str() && k["refresh_exp"].as_u64().unwrap_or(0) > t));
            let Some(i) = found else {
                return oauth_error("invalid_grant", "Unknown or expired refresh token.");
            };
            let client = st.store["tokens"][i]["client"].as_str().unwrap_or("").to_string();
            if !get("client_id").is_empty() && get("client_id") != client {
                return oauth_error("invalid_grant", "The refresh token belongs to another client.");
            }
            match o.issue(&mut st, &client, Some(i)) {
                Ok(out) => reply(StatusCode::OK, out),
                Err(_) => reply(StatusCode::INTERNAL_SERVER_ERROR, json!({"error": "server_error", "error_description": "Failed to save token."})),
            }
        }
        _ => oauth_error("unsupported_grant_type", "Use authorization_code or refresh_token."),
    }
}

async fn register(State(app): State<Arc<App>>, body: axum::body::Bytes) -> Response {
    let Some(o) = &app.oauth else { return StatusCode::NOT_FOUND.into_response() };
    let Ok(doc) = serde_json::from_slice::<Value>(&body) else {
        return oauth_error("invalid_client_metadata", "Body must be JSON.");
    };
    let redirects: Vec<String> = doc["redirect_uris"].as_array().map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect()).unwrap_or_default();
    if redirects.is_empty() || redirects.len() > 10 || !redirects.iter().all(|r| r.len() < 500 && redirect_ok(r)) {
        return oauth_error("invalid_redirect_uri", "redirect_uris must be https addresses, or http on this computer.");
    }
    let name: String = doc["client_name"].as_str().unwrap_or("").chars().take(80).collect();
    let id = format!("c_{}", random(12));
    let t = now();
    let mut st = o.st.lock().unwrap();
    let mut next = st.store.clone();
    // Anyone can register, so the list is kept short: clients nobody signed in with go first.
    if next["clients"].as_object().map(|m| m.len()).unwrap_or(0) >= MAX_CLIENTS {
        let used: Vec<String> = next["tokens"].as_array().map(|a| a.iter().filter_map(|k| k["client"].as_str().map(String::from)).collect()).unwrap_or_default();
        if let Some(m) = next["clients"].as_object_mut() {
            let mut idle: Vec<(u64, String)> = m.iter().filter(|(k, _)| !used.contains(k)).map(|(k, v)| (v["created"].as_u64().unwrap_or(0), k.clone())).collect();
            if idle.is_empty() {
                return reply(StatusCode::TOO_MANY_REQUESTS, json!({"error": "Client registration limit reached."}));
            }
            idle.sort();
            for (_, k) in idle.iter().take(MAX_CLIENTS / 2) {
                m.remove(k);
            }
        }
    }
    next["clients"][&id] = json!({"name": name, "redirect_uris": redirects, "created": t});
    if o.commit(&mut st, next).is_err() {
        return reply(StatusCode::INTERNAL_SERVER_ERROR, json!({"error": "server_error", "error_description": "Failed to save client."}));
    }
    reply(
        StatusCode::CREATED,
        json!({
            "client_id": id, "client_id_issued_at": t, "client_name": name, "redirect_uris": redirects,
            "token_endpoint_auth_method": "none", "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
        }),
    )
}

async fn resource_meta(State(app): State<Arc<App>>) -> Response {
    let Some(o) = &app.oauth else { return StatusCode::NOT_FOUND.into_response() };
    reply(
        StatusCode::OK,
        json!({
            "resource": format!("{}/mcp", o.public),
            "authorization_servers": [o.public],
            "bearer_methods_supported": ["header"],
            "scopes_supported": ["devices"],
            "resource_name": "MagiControl",
        }),
    )
}

async fn server_meta(State(app): State<Arc<App>>) -> Response {
    let Some(o) = &app.oauth else { return StatusCode::NOT_FOUND.into_response() };
    let u = &o.public;
    reply(
        StatusCode::OK,
        json!({
            "issuer": u,
            "authorization_endpoint": format!("{u}/authorize"),
            "token_endpoint": format!("{u}/token"),
            "registration_endpoint": format!("{u}/register"),
            "response_types_supported": ["code"],
            "response_modes_supported": ["query"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": ["none"],
            "scopes_supported": ["devices"],
            "client_id_metadata_document_supported": true,
            "authorization_response_iss_parameter_supported": true,
        }),
    )
}

pub fn routes() -> Router<Arc<App>> {
    Router::new()
        .route("/.well-known/oauth-protected-resource", get(resource_meta))
        .route("/.well-known/oauth-protected-resource/mcp", get(resource_meta))
        .route("/.well-known/oauth-authorization-server", get(server_meta))
        .route("/.well-known/oauth-authorization-server/mcp", get(server_meta))
        .route("/.well-known/openid-configuration", get(server_meta))
        .route("/authorize", get(authorize_page).post(authorize))
        .route("/token", post(token))
        .route("/register", post(register))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sign_in_form_from_another_site_is_refused() {
        let with = |pairs: &[(&'static str, &'static str)]| {
            let mut h = HeaderMap::new();
            for (k, v) in pairs {
                h.insert(*k, v.parse().unwrap());
            }
            h
        };
        let public = "https://gate.example";
        assert!(own_form(public, &with(&[])));
        assert!(own_form(public, &with(&[("origin", "https://gate.example"), ("sec-fetch-site", "same-origin")])));
        assert!(!own_form(public, &with(&[("origin", "https://evil.example")])));
        assert!(!own_form(public, &with(&[("origin", "null")])));
        assert!(!own_form(public, &with(&[("origin", "https://gate.example"), ("sec-fetch-site", "cross-site")])));
        assert!(!own_form(public, &with(&[("origin", "http://gate.example")])));
    }

    #[test]
    fn existing_invalid_store_is_preserved() {
        let dir = std::env::temp_dir().join(format!("magi-oauth-test-{}", random(12)));
        std::fs::create_dir(&dir).unwrap();
        let path = dir.join("oauth.json");
        for invalid in ["{", "null", r#"{"clients":[],"tokens":[]}"#] {
            std::fs::write(&path, invalid).unwrap();
            assert!(OAuth::new("https://example.invalid".into(), &dir, Some("test passphrase".into())).is_err());
            assert_eq!(std::fs::read_to_string(&path).unwrap(), invalid);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn failed_rotation_keeps_previous_token_until_a_successful_retry() {
        let dir = std::env::temp_dir().join(format!("magi-oauth-test-{}", random(12)));
        let open = || OAuth::new("https://example.invalid".into(), &dir, Some("test passphrase".into())).unwrap();
        let oauth = open();
        let mut st = oauth.st.lock().unwrap();
        oauth.issue(&mut st, "client", None).unwrap();
        let original = st.store.clone();
        // A directory at the temporary file path deterministically makes the write fail.
        let obstacle = oauth.file.with_extension("tmp");
        std::fs::create_dir(&obstacle).unwrap();
        assert!(oauth.issue(&mut st, "client", Some(0)).is_err());
        assert_eq!(st.store, original);
        assert_eq!(open().st.lock().unwrap().store, original);
        std::fs::remove_dir(obstacle).unwrap();
        oauth.issue(&mut st, "client", Some(0)).unwrap();
        assert_ne!(st.store["tokens"][0]["refresh"], original["tokens"][0]["refresh"]);
        assert_eq!(st.store["tokens"].as_array().unwrap().len(), 1);
        assert_eq!(open().st.lock().unwrap().store, st.store);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
