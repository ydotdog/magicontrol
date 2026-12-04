//! MCP over HTTP (POST /mcp, plain JSON replies).
//! Without a public URL it answers this computer only. With one it is a gateway: every request needs
//! a token that was handed out through the sign-in in oauth.rs.

use std::path::Path;
use std::sync::Arc;

use axum::body::Bytes;
use axum::extract::State;
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::Router;
use serde_json::json;

use crate::host::Host;
use crate::oauth::OAuth;
use crate::rpc;

pub struct App {
    pub host: Host,
    pub oauth: Option<OAuth>,
}

fn local_name(h: &str) -> bool {
    let name = if let Some(rest) = h.strip_prefix('[') { rest.split(']').next().unwrap_or("") } else { h.rsplit_once(':').map(|(a, _)| a).unwrap_or(h) };
    matches!(name, "localhost" | "127.0.0.1" | "::1")
}

/// On this computer only: turn away web pages (and DNS tricks) that try to reach us through a browser.
fn local_only(h: &HeaderMap) -> bool {
    let host = h.get(header::HOST).and_then(|v| v.to_str().ok()).unwrap_or("");
    if !local_name(host) {
        return false;
    }
    match h.get(header::ORIGIN).and_then(|v| v.to_str().ok()) {
        None => true,
        Some(o) => url::Url::parse(o).ok().and_then(|u| u.host_str().map(|s| local_name(s.trim_matches(|c| c == '[' || c == ']')))).unwrap_or(false),
    }
}

fn json_reply(status: StatusCode, v: serde_json::Value) -> Response {
    (status, [(header::CONTENT_TYPE, "application/json"), (header::CACHE_CONTROL, "no-store")], v.to_string()).into_response()
}

async fn mcp(State(app): State<Arc<App>>, headers: HeaderMap, body: Bytes) -> Response {
    match &app.oauth {
        None => {
            if !local_only(&headers) {
                return json_reply(StatusCode::FORBIDDEN, json!({"error": "This MCP server only answers requests from this computer."}));
            }
        }
        Some(o) => {
            let bearer = headers
                .get(header::AUTHORIZATION)
                .and_then(|v| v.to_str().ok())
                .and_then(|v| v.strip_prefix("Bearer ").or_else(|| v.strip_prefix("bearer ")))
                .unwrap_or("");
            if !o.check(bearer) {
                let mut r = json_reply(StatusCode::UNAUTHORIZED, json!({"error": "invalid_token"}));
                let challenge = format!("Bearer resource_metadata=\"{}/.well-known/oauth-protected-resource/mcp\", scope=\"devices\"", o.public);
                if let Ok(v) = HeaderValue::from_str(&challenge) {
                    r.headers_mut().insert(header::WWW_AUTHENTICATE, v);
                }
                return r;
            }
        }
    }
    let Ok(text) = std::str::from_utf8(&body) else {
        return json_reply(StatusCode::BAD_REQUEST, json!({"error": "Body must be UTF-8 JSON."}));
    };
    match rpc::body(&app.host, text).await {
        Some(reply) => json_reply(StatusCode::OK, reply),
        None => StatusCode::ACCEPTED.into_response(),
    }
}

async fn no_stream() -> Response {
    (StatusCode::METHOD_NOT_ALLOWED, [(header::ALLOW, "POST")]).into_response()
}

pub async fn serve(host: Host, listen: &str, public: Option<String>, data: &Path, pass: Option<String>) -> Result<(), String> {
    let oauth = match &public {
        Some(u) => {
            if !u.starts_with("https://") {
                eprintln!("magi-mcp: warning: --public-url is not https; cloud AIs will refuse it.");
            }
            Some(OAuth::new(u.clone(), data, pass)?)
        }
        None => None,
    };
    let gateway = oauth.is_some();
    let app = Arc::new(App { host, oauth });
    let mut router = Router::new().route("/mcp", post(mcp).get(no_stream).delete(no_stream));
    if gateway {
        router = router.merge(crate::oauth::routes()).layer(
            tower_http::cors::CorsLayer::new()
                .allow_origin(tower_http::cors::Any)
                .allow_methods(tower_http::cors::Any)
                .allow_headers(tower_http::cors::Any)
                .expose_headers([header::WWW_AUTHENTICATE]),
        );
    }
    let addresses: Vec<_> = tokio::net::lookup_host(listen).await.map_err(|e| e.to_string())?.collect();
    if !gateway && addresses.iter().any(|addr| !addr.ip().is_loopback()) {
        return Err("Local mode requires a loopback listener. Configure --public-url for a gateway.".into());
    }
    let listener = tokio::net::TcpListener::bind(addresses.as_slice()).await.map_err(|e| format!("Cannot listen on {listen}: {e}"))?;
    match &public {
        Some(u) => eprintln!("magi-mcp: gateway on http://{listen}, to be reached as {u}/mcp"),
        None => eprintln!("magi-mcp: MCP at http://{listen}/mcp (this computer only)"),
    }
    let state = app.clone();
    tokio::spawn(async move {
        if let Err(e) = state.host.ready().await {
            eprintln!("magi-mcp: not connected to MagiHost yet: {e}");
        } else {
            eprintln!("magi-mcp: connected to {}", state.host.host_name());
        }
    });
    axum::serve(listener, router.with_state(app)).await.map_err(|e| e.to_string())
}
