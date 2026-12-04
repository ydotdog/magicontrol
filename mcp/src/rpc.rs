//! MCP as plain JSON-RPC: the handful of methods a tool server needs, the same over stdio and HTTP.

use std::time::Duration;

use serde_json::{json, Value};

use crate::host::Host;
use crate::tools;

const VERSIONS: [&str; 4] = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

fn error(id: &Value, code: i64, message: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}})
}

/// One incoming message → the reply, if it wants one (notifications and replies get none).
pub async fn handle(host: &Host, msg: &Value) -> Option<Value> {
    let Some(method) = msg["method"].as_str() else {
        return msg.get("id").filter(|_| msg.get("result").is_none() && msg.get("error").is_none()).map(|id| error(id, -32600, "Invalid request"));
    };
    let id = msg.get("id").filter(|v| !v.is_null())?;
    let p = &msg["params"];
    let result = match method {
        "initialize" => {
            let asked = p["protocolVersion"].as_str().unwrap_or("");
            json!({
                "protocolVersion": if VERSIONS.contains(&asked) { asked } else { VERSIONS[0] },
                "capabilities": {"tools": {"listChanged": false}},
                "serverInfo": {"name": "magicontrol", "title": "MagiControl", "version": env!("CARGO_PKG_VERSION")},
                "instructions": tools::INSTRUCTIONS,
            })
        }
        "ping" => json!({}),
        "tools/list" => {
            // A look-only connection is not shown the tools it may not use.
            let _ = tokio::time::timeout(Duration::from_secs(3), host.ready()).await;
            let mut list = tools::list();
            if host.grant()["level"] == "view" {
                if let Some(a) = list.as_array_mut() {
                    a.retain(|t| t["annotations"]["readOnlyHint"] == true);
                }
            }
            json!({"tools": list})
        }
        "tools/call" => {
            let Some(name) = p["name"].as_str() else {
                return Some(error(id, -32602, "Missing tool name"));
            };
            let empty = json!({});
            let args = if p["arguments"].is_object() { &p["arguments"] } else { &empty };
            match tools::call(host, name, args).await {
                Ok(content) => json!({"content": content, "isError": false}),
                Err(e) => json!({"content": [{"type": "text", "text": e}], "isError": true}),
            }
        }
        "resources/list" => json!({"resources": []}),
        "resources/templates/list" => json!({"resourceTemplates": []}),
        "prompts/list" => json!({"prompts": []}),
        _ => return Some(error(id, -32601, "Method not found")),
    };
    Some(json!({"jsonrpc": "2.0", "id": id, "result": result}))
}

/// A whole request body: one message, or a batch of them.
pub async fn body(host: &Host, text: &str) -> Option<Value> {
    let Ok(v) = serde_json::from_str::<Value>(text) else {
        return Some(error(&Value::Null, -32700, "Parse error"));
    };
    match v {
        Value::Array(items) => {
            let mut out = Vec::new();
            for m in &items {
                if let Some(r) = handle(host, m).await {
                    out.push(r);
                }
            }
            (!out.is_empty()).then(|| Value::Array(out))
        }
        m => handle(host, &m).await,
    }
}
