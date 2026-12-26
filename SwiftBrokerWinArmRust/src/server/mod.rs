pub mod http_ws;

use serde_json::{json, Value};
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, mpsc, watch};
use tokio::task::JoinHandle;
use uuid::Uuid;

use crate::audio::recorder::AudioRecorderService;
use crate::hubs::mic_hub::MicHub;
use crate::hubs::stub_hubs::{DvrHub, PedalHub, SpmHub};
use crate::hubs::{HubInvocationOutcome, SignalRHub};
use crate::models::ServerStatus;
use crate::server::http_ws::{
    cors_headers, read_http_request, read_ws_message, write_http_response, write_ws_frame,
    write_ws_upgrade_response, HttpRequest, WsFrame,
};

const RECORD_SEPARATOR: u8 = 0x1E;

pub struct SignalRServer {
    mic_hub: Arc<dyn SignalRHub>,
    spm_hub: Arc<dyn SignalRHub>,
    pedal_hub: Arc<dyn SignalRHub>,
    dvr_hub: Arc<dyn SignalRHub>,
}

impl SignalRServer {
    pub fn new(recorder: Arc<AudioRecorderService>) -> Self {
        Self {
            mic_hub: Arc::new(MicHub::new(recorder)),
            spm_hub: Arc::new(SpmHub),
            pedal_hub: Arc::new(PedalHub),
            dvr_hub: Arc::new(DvrHub),
        }
    }

    fn hub_for(&self, path: &str) -> Option<Arc<dyn SignalRHub>> {
        match path.to_ascii_lowercase().as_str() {
            "/michub" => Some(Arc::clone(&self.mic_hub)),
            "/spmhub" => Some(Arc::clone(&self.spm_hub)),
            "/pedalhub" => Some(Arc::clone(&self.pedal_hub)),
            "/dvrhub" => Some(Arc::clone(&self.dvr_hub)),
            _ => None,
        }
    }

    pub async fn run(
        self: Arc<Self>,
        listener: TcpListener,
        mut shutdown: watch::Receiver<bool>,
    ) {
        loop {
            tokio::select! {
                res = listener.accept() => {
                    match res {
                        Ok((stream, _peer)) => {
                            let server = Arc::clone(&self);
                            tokio::spawn(async move {
                                let _ = server.handle_connection(stream).await;
                            });
                        }
                        Err(err) => {
                            eprintln!("Accept error: {err}");
                        }
                    }
                }
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        break;
                    }
                }
            }
        }
    }

    pub async fn bind(host: &str, port: u16) -> std::io::Result<(TcpListener, SocketAddr)> {
        let addr: SocketAddr = format!("{host}:{port}").parse().map_err(|e| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, format!("invalid addr: {e}"))
        })?;
        let listener = TcpListener::bind(addr).await?;
        let local = listener.local_addr()?;
        Ok((listener, local))
    }

    async fn handle_connection(&self, mut stream: TcpStream) -> std::io::Result<()> {
        let mut buf = Vec::new();
        loop {
            let req = match read_http_request(&mut stream, &mut buf).await? {
                Some(r) => r,
                None => return Ok(()),
            };

            let mut headers = cors_headers(&req);

            if req.method == "OPTIONS" {
                write_http_response(&mut stream, 204, "No Content", &headers, &[], req.wants_close())
                    .await?;
                if req.wants_close() {
                    return Ok(());
                }
                continue;
            }

            if req.path == "/" && req.method == "GET" {
                let status = ServerStatus {
                    name: "SwiftBrokerWinArmRust".to_string(),
                    architecture: architecture_label().to_string(),
                    status: "running".to_string(),
                };
                let body = serde_json::to_vec(&status).unwrap_or_else(|_| b"{}".to_vec());
                headers.push((
                    "Content-Type".to_string(),
                    "application/json; charset=utf-8".to_string(),
                ));
                write_http_response(&mut stream, 200, "OK", &headers, &body, req.wants_close())
                    .await?;
                if req.wants_close() {
                    return Ok(());
                }
                continue;
            }

            if req.path.ends_with("/negotiate") && req.method == "POST" {
                let hub_path = &req.path[..req.path.len() - "/negotiate".len()];
                if self.hub_for(hub_path).is_none() {
                    write_http_response(
                        &mut stream,
                        404,
                        "Not Found",
                        &headers,
                        &[],
                        req.wants_close(),
                    )
                    .await?;
                    if req.wants_close() {
                        return Ok(());
                    }
                    continue;
                }

                let conn_id = generate_token();
                let negotiate_version: i32 = req
                    .query
                    .get("negotiateVersion")
                    .and_then(|s| s.parse().ok())
                    .unwrap_or(0);

                let mut payload = json!({
                    "connectionId": conn_id,
                    "availableTransports": [
                        {
                            "transport": "WebSockets",
                            "transferFormats": ["Text", "Binary"]
                        }
                    ]
                });
                if negotiate_version >= 1 {
                    if let Some(obj) = payload.as_object_mut() {
                        obj.insert("negotiateVersion".to_string(), json!(1));
                        obj.insert("connectionToken".to_string(), json!(conn_id));
                    }
                }
                let body = serde_json::to_vec(&payload).unwrap_or_else(|_| b"{}".to_vec());
                headers.push((
                    "Content-Type".to_string(),
                    "application/json; charset=utf-8".to_string(),
                ));
                write_http_response(&mut stream, 200, "OK", &headers, &body, req.wants_close())
                    .await?;
                if req.wants_close() {
                    return Ok(());
                }
                continue;
            }

            if let Some(hub) = self.hub_for(&req.path) {
                if req.is_websocket_upgrade() {
                    let conn_id = req
                        .query
                        .get("id")
                        .cloned()
                        .unwrap_or_else(generate_token);
                    let key = req
                        .headers
                        .get("sec-websocket-key")
                        .cloned()
                        .unwrap_or_default();
                    write_ws_upgrade_response(&mut stream, &key).await?;
                    return run_ws_session(stream, buf, hub, conn_id, req).await;
                }

                headers.push(("Content-Type".to_string(), "text/plain".to_string()));
                write_http_response(
                    &mut stream,
                    400,
                    "Bad Request",
                    &headers,
                    b"WebSocket connection required.",
                    req.wants_close(),
                )
                .await?;
                if req.wants_close() {
                    return Ok(());
                }
                continue;
            }

            write_http_response(&mut stream, 404, "Not Found", &headers, &[], req.wants_close())
                .await?;
            if req.wants_close() {
                return Ok(());
            }
        }
    }
}

async fn run_ws_session(
    stream: TcpStream,
    mut buf: Vec<u8>,
    hub: Arc<dyn SignalRHub>,
    conn_id: String,
    _req: HttpRequest,
) -> std::io::Result<()> {
    let (mut reader, mut writer) = stream.into_split();
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<(u8, Vec<u8>)>();

    let writer_task = tokio::spawn(async move {
        while let Some((opcode, payload)) = out_rx.recv().await {
            if write_ws_frame(&mut writer, opcode, &payload).await.is_err() {
                break;
            }
        }
    });

    let mut handshake_completed = false;
    let mut signalr_buf: Vec<u8> = Vec::new();
    let mut active_streams: HashMap<String, JoinHandle<()>> = HashMap::new();
    let mut keepalive = tokio::time::interval(Duration::from_secs(15));
    keepalive.tick().await; // consume immediate first tick

    let mut close_sent = false;

    loop {
        tokio::select! {
            _ = keepalive.tick() => {
                if handshake_completed {
                    send_signalr_json(&out_tx, &json!({ "type": 6 }));
                }
            }
            frame_res = read_ws_message(&mut reader, &mut buf) => {
                let frame = match frame_res {
                    Ok(Some(f)) => f,
                    _ => break,
                };

                match frame {
                    WsFrame::Close => {
                        let _ = out_tx.send((0x8, Vec::new()));
                        break;
                    }
                    WsFrame::Ping(payload) => {
                        let _ = out_tx.send((0xA, payload));
                    }
                    WsFrame::Pong => {}
                    WsFrame::Text(data) | WsFrame::Binary(data) => {
                        signalr_buf.extend_from_slice(&data);
                        while let Some(sep_idx) = signalr_buf.iter().position(|&b| b == RECORD_SEPARATOR) {
                            let msg_bytes: Vec<u8> = signalr_buf.drain(..sep_idx).collect();
                            signalr_buf.remove(0); // consume 0x1E
                            if msg_bytes.is_empty() {
                                continue;
                            }
                            let json_val: Value = match serde_json::from_slice(&msg_bytes) {
                                Ok(v) => v,
                                Err(_) => continue,
                            };

                            if !handshake_completed {
                                let proto = json_val
                                    .get("protocol")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_ascii_lowercase();
                                if proto == "json" {
                                    handshake_completed = true;
                                    send_signalr_json(&out_tx, &json!({}));
                                    hub.on_connected(&conn_id);
                                } else {
                                    send_signalr_json(&out_tx, &json!({ "error": "Unsupported protocol." }));
                                    let _ = out_tx.send((0x8, Vec::new()));
                                    close_sent = true;
                                    break;
                                }
                                continue;
                            }

                            let msg_type = json_val
                                .get("type")
                                .and_then(|v| v.as_i64())
                                .unwrap_or(0);

                            match msg_type {
                                1 => {
                                    let inv_id = json_val
                                        .get("invocationId")
                                        .and_then(|v| v.as_str())
                                        .map(|s| s.to_string());
                                    let target = json_val
                                        .get("target")
                                        .and_then(|v| v.as_str())
                                        .unwrap_or("");
                                    let args = json_val
                                        .get("arguments")
                                        .and_then(|v| v.as_array())
                                        .map(|a| a.as_slice())
                                        .unwrap_or(&[]);

                                    match hub.invoke(target, args, &conn_id) {
                                        HubInvocationOutcome::Void => {
                                            if let Some(id) = inv_id {
                                                send_completion(&out_tx, &id, None, None);
                                            }
                                        }
                                        HubInvocationOutcome::Json(val) => {
                                            if let Some(id) = inv_id {
                                                send_completion(&out_tx, &id, Some(val), None);
                                            }
                                        }
                                        HubInvocationOutcome::Error(err) => {
                                            if let Some(id) = inv_id {
                                                send_completion(&out_tx, &id, None, Some(&err));
                                            }
                                        }
                                        HubInvocationOutcome::Stream(mut rx) => {
                                            if let Some(id) = inv_id {
                                                let tx = out_tx.clone();
                                                let stream_id = id.clone();
                                                let handle = tokio::spawn(async move {
                                                    loop {
                                                        match rx.recv().await {
                                                            Ok(dto) => {
                                                                let item = serde_json::to_value(dto)
                                                                    .unwrap_or(Value::Null);
                                                                send_stream_item(&tx, &stream_id, item);
                                                            }
                                                            Err(broadcast::error::RecvError::Lagged(_)) => {
                                                                continue;
                                                            }
                                                            Err(broadcast::error::RecvError::Closed) => {
                                                                send_completion(&tx, &stream_id, None, None);
                                                                break;
                                                            }
                                                        }
                                                    }
                                                });
                                                if let Some(old) = active_streams.insert(id, handle) {
                                                    old.abort();
                                                }
                                            }
                                        }
                                        HubInvocationOutcome::AsyncTask(fut) => {
                                            if let Some(id) = inv_id {
                                                let tx = out_tx.clone();
                                                tokio::spawn(async move {
                                                    match fut.await {
                                                        Ok(res) => send_completion(&tx, &id, res, None),
                                                        Err(err) => send_completion(&tx, &id, None, Some(&err)),
                                                    }
                                                });
                                            } else {
                                                tokio::spawn(async move {
                                                    let _ = fut.await;
                                                });
                                            }
                                        }
                                    }
                                }
                                5 => {
                                    if let Some(id) = json_val.get("invocationId").and_then(|v| v.as_str()) {
                                        if let Some(handle) = active_streams.remove(id) {
                                            handle.abort();
                                        }
                                    }
                                }
                                6 => {}
                                7 => {
                                    let _ = out_tx.send((0x8, Vec::new()));
                                    close_sent = true;
                                    break;
                                }
                                _ => {}
                            }
                        }
                        if close_sent {
                            break;
                        }
                    }
                }
            }
        }
    }

    for (_, handle) in active_streams.drain() {
        handle.abort();
    }
    if handshake_completed {
        hub.on_disconnected(&conn_id);
    }
    drop(out_tx);
    let _ = writer_task.await;
    Ok(())
}

fn send_signalr_json(tx: &mpsc::UnboundedSender<(u8, Vec<u8>)>, value: &Value) {
    if let Ok(mut bytes) = serde_json::to_vec(value) {
        bytes.push(RECORD_SEPARATOR);
        let _ = tx.send((0x1, bytes));
    }
}

fn send_stream_item(tx: &mpsc::UnboundedSender<(u8, Vec<u8>)>, invocation_id: &str, item: Value) {
    send_signalr_json(
        tx,
        &json!({
            "type": 2,
            "invocationId": invocation_id,
            "item": item
        }),
    );
}

fn send_completion(
    tx: &mpsc::UnboundedSender<(u8, Vec<u8>)>,
    invocation_id: &str,
    result: Option<Value>,
    error: Option<&str>,
) {
    let msg = if let Some(err) = error {
        json!({
            "type": 3,
            "invocationId": invocation_id,
            "error": err
        })
    } else if let Some(res) = result {
        json!({
            "type": 3,
            "invocationId": invocation_id,
            "result": res
        })
    } else {
        json!({
            "type": 3,
            "invocationId": invocation_id
        })
    };
    send_signalr_json(tx, &msg);
}

fn generate_token() -> String {
    Uuid::new_v4().simple().to_string()
}

fn architecture_label() -> &'static str {
    match std::env::consts::ARCH {
        "aarch64" => "Arm64",
        "x86_64" => "X64",
        other => other,
    }
}
