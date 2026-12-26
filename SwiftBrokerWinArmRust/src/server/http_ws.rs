use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use sha1::{Digest, Sha1};
use std::collections::HashMap;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::TcpStream;

pub const MAX_MESSAGE_SIZE: usize = 64 * 1024 * 1024; // 64 MB, matching Arm64MicBroker

#[derive(Debug, Clone)]
pub struct HttpRequest {
    pub method: String,
    pub path: String,
    pub query: HashMap<String, String>,
    pub headers: HashMap<String, String>,
    #[allow(dead_code)]
    pub body: Vec<u8>,
}

impl HttpRequest {
    pub fn is_websocket_upgrade(&self) -> bool {
        self.headers
            .get("upgrade")
            .map(|v| v.eq_ignore_ascii_case("websocket"))
            .unwrap_or(false)
            && self.headers.contains_key("sec-websocket-key")
    }

    pub fn wants_close(&self) -> bool {
        self.headers
            .get("connection")
            .map(|v| v.to_ascii_lowercase().contains("close"))
            .unwrap_or(false)
    }
}

pub fn cors_headers(req: &HttpRequest) -> Vec<(String, String)> {
    let origin = req
        .headers
        .get("origin")
        .cloned()
        .unwrap_or_else(|| "*".to_string());
    let allow_headers = req
        .headers
        .get("access-control-request-headers")
        .cloned()
        .unwrap_or_else(|| {
            "Content-Type, x-requested-with, x-signalr-user-agent, Authorization".to_string()
        });
    let mut headers = vec![
        ("Access-Control-Allow-Origin".to_string(), origin),
        ("Access-Control-Allow-Credentials".to_string(), "true".to_string()),
        (
            "Access-Control-Allow-Methods".to_string(),
            "GET, POST, DELETE, OPTIONS".to_string(),
        ),
        ("Access-Control-Allow-Headers".to_string(), allow_headers),
        ("Vary".to_string(), "Origin".to_string()),
    ];
    if req
        .headers
        .contains_key("access-control-request-private-network")
    {
        headers.push((
            "Access-Control-Allow-Private-Network".to_string(),
            "true".to_string(),
        ));
    }
    headers
}

pub async fn read_http_request(
    stream: &mut TcpStream,
    buf: &mut Vec<u8>,
) -> std::io::Result<Option<HttpRequest>> {
    loop {
        if let Some(req) = try_parse_http_request(buf)? {
            return Ok(Some(req));
        }
        let mut tmp = [0u8; 8192];
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            return Ok(None);
        }
        buf.extend_from_slice(&tmp[..n]);
        if buf.len() > MAX_MESSAGE_SIZE + 65_536 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "HTTP request exceeds maximum size",
            ));
        }
    }
}

fn try_parse_http_request(buf: &mut Vec<u8>) -> std::io::Result<Option<HttpRequest>> {
    let header_end = match find_subsequence(buf, b"\r\n\r\n") {
        Some(pos) => pos,
        None => return Ok(None),
    };

    let header_str = std::str::from_utf8(&buf[..header_end]).map_err(|_| {
        std::io::Error::new(std::io::ErrorKind::InvalidData, "invalid UTF-8 in headers")
    })?;

    let mut lines = header_str.split("\r\n");
    let request_line = match lines.next() {
        Some(line) => line,
        None => {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "missing request line",
            ))
        }
    };

    let mut parts = request_line.split_whitespace();
    let method = match parts.next() {
        Some(m) => m.to_ascii_uppercase(),
        None => {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "missing HTTP method",
            ))
        }
    };
    let raw_target = match parts.next() {
        Some(t) => t,
        None => {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "missing HTTP target",
            ))
        }
    };

    let mut headers = HashMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }

    let body_start = header_end + 4;
    let is_chunked = headers
        .get("transfer-encoding")
        .map(|v| v.to_ascii_lowercase().contains("chunked"))
        .unwrap_or(false);

    let (body, consumed) = if is_chunked {
        match parse_chunked_body(&buf[body_start..]) {
            Some((b, used)) => (b, body_start + used),
            None => return Ok(None),
        }
    } else if let Some(len_str) = headers.get("content-length") {
        let len: usize = len_str.parse().unwrap_or(0);
        if buf.len() < body_start + len {
            return Ok(None);
        }
        (buf[body_start..body_start + len].to_vec(), body_start + len)
    } else {
        (Vec::new(), body_start)
    };

    let (path, query) = split_path_and_query(raw_target);
    buf.drain(..consumed);

    Ok(Some(HttpRequest {
        method,
        path,
        query,
        headers,
        body,
    }))
}

fn parse_chunked_body(data: &[u8]) -> Option<(Vec<u8>, usize)> {
    let mut cursor = 0usize;
    let mut out = Vec::new();
    loop {
        let rel_end = find_subsequence(&data[cursor..], b"\r\n")?;
        let line = std::str::from_utf8(&data[cursor..cursor + rel_end]).ok()?;
        let hex_part = line.split(';').next().unwrap_or(line).trim();
        let chunk_size = usize::from_str_radix(hex_part, 16).ok()?;
        cursor += rel_end + 2;
        if chunk_size == 0 {
            if data.len() < cursor + 2 {
                return None;
            }
            return Some((out, cursor + 2));
        }
        if data.len() < cursor + chunk_size + 2 {
            return None;
        }
        out.extend_from_slice(&data[cursor..cursor + chunk_size]);
        cursor += chunk_size + 2;
    }
}

fn split_path_and_query(raw_target: &str) -> (String, HashMap<String, String>) {
    let (raw_path, raw_query) = match raw_target.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (raw_target, None),
    };
    let mut path = raw_path.to_string();
    if path.len() > 1 && path.ends_with('/') {
        path.pop();
    }
    let mut query = HashMap::new();
    if let Some(q) = raw_query {
        for pair in q.split('&') {
            if pair.is_empty() {
                continue;
            }
            let (k, v) = match pair.split_once('=') {
                Some((k, v)) => (percent_decode(k), percent_decode(v)),
                None => (percent_decode(pair), String::new()),
            };
            query.insert(k, v);
        }
    }
    (path, query)
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(b) = u8::from_str_radix(hex, 16) {
                    out.push(b);
                    i += 3;
                    continue;
                }
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub async fn write_http_response(
    stream: &mut TcpStream,
    status: u16,
    status_text: &str,
    headers: &[(String, String)],
    body: &[u8],
    close: bool,
) -> std::io::Result<()> {
    let mut resp = format!("HTTP/1.1 {status} {status_text}\r\n");
    for (k, v) in headers {
        resp.push_str(k);
        resp.push_str(": ");
        resp.push_str(v);
        resp.push_str("\r\n");
    }
    resp.push_str(&format!("Content-Length: {}\r\n", body.len()));
    if close {
        resp.push_str("Connection: close\r\n");
    }
    resp.push_str("\r\n");

    stream.write_all(resp.as_bytes()).await?;
    if !body.is_empty() {
        stream.write_all(body).await?;
    }
    stream.flush().await
}

pub fn websocket_accept_key(key: &str) -> String {
    let mut hasher = Sha1::new();
    hasher.update(key.as_bytes());
    hasher.update(b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    BASE64.encode(hasher.finalize())
}

pub async fn write_ws_upgrade_response(
    stream: &mut TcpStream,
    sec_websocket_key: &str,
) -> std::io::Result<()> {
    let accept = websocket_accept_key(sec_websocket_key);
    let resp = format!(
        "HTTP/1.1 101 Switching Protocols\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Accept: {accept}\r\n\
         \r\n"
    );
    stream.write_all(resp.as_bytes()).await?;
    stream.flush().await
}

pub enum WsFrame {
    Text(Vec<u8>),
    Binary(Vec<u8>),
    Ping(Vec<u8>),
    Pong,
    Close,
}

pub fn encode_ws_frame(opcode: u8, payload: &[u8]) -> Vec<u8> {
    let len = payload.len();
    let mut frame = Vec::with_capacity(len + 10);
    frame.push(0x80 | (opcode & 0x0F));
    if len < 126 {
        frame.push(len as u8);
    } else if len <= 65_535 {
        frame.push(126);
        frame.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        frame.push(127);
        frame.extend_from_slice(&(len as u64).to_be_bytes());
    }
    frame.extend_from_slice(payload);
    frame
}

pub async fn write_ws_frame(
    writer: &mut OwnedWriteHalf,
    opcode: u8,
    payload: &[u8],
) -> std::io::Result<()> {
    let frame = encode_ws_frame(opcode, payload);
    writer.write_all(&frame).await?;
    writer.flush().await
}

pub async fn read_ws_message(
    reader: &mut OwnedReadHalf,
    buf: &mut Vec<u8>,
) -> std::io::Result<Option<WsFrame>> {
    let mut frag_opcode: Option<u8> = None;
    let mut frag_buf: Vec<u8> = Vec::new();

    loop {
        if let Some((fin, opcode, payload)) = try_parse_ws_frame(buf)? {
            match opcode {
                0x8 => return Ok(Some(WsFrame::Close)),
                0x9 => return Ok(Some(WsFrame::Ping(payload))),
                0xA => return Ok(Some(WsFrame::Pong)),
                0x1 | 0x2 => {
                    if fin {
                        return Ok(Some(if opcode == 0x1 {
                            WsFrame::Text(payload)
                        } else {
                            WsFrame::Binary(payload)
                        }));
                    } else {
                        frag_opcode = Some(opcode);
                        frag_buf = payload;
                    }
                }
                0x0 => {
                    frag_buf.extend_from_slice(&payload);
                    if frag_buf.len() > MAX_MESSAGE_SIZE {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "fragmented WebSocket message exceeds limit",
                        ));
                    }
                    if fin {
                        let op = frag_opcode.unwrap_or(0x1);
                        return Ok(Some(if op == 0x1 {
                            WsFrame::Text(frag_buf)
                        } else {
                            WsFrame::Binary(frag_buf)
                        }));
                    }
                }
                _ => {}
            }
            continue;
        }

        let mut tmp = [0u8; 16_384];
        let n = reader.read(&mut tmp).await?;
        if n == 0 {
            return Ok(None);
        }
        buf.extend_from_slice(&tmp[..n]);
        if buf.len() > MAX_MESSAGE_SIZE + 65_536 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "WebSocket buffer exceeds limit",
            ));
        }
    }
}

fn try_parse_ws_frame(buf: &mut Vec<u8>) -> std::io::Result<Option<(bool, u8, Vec<u8>)>> {
    if buf.len() < 2 {
        return Ok(None);
    }
    let b0 = buf[0];
    let b1 = buf[1];
    let fin = (b0 & 0x80) != 0;
    let opcode = b0 & 0x0F;
    let masked = (b1 & 0x80) != 0;
    let mut payload_len = (b1 & 0x7F) as u64;
    let mut header_len = 2usize;

    if payload_len == 126 {
        if buf.len() < 4 {
            return Ok(None);
        }
        payload_len = u16::from_be_bytes([buf[2], buf[3]]) as u64;
        header_len = 4;
    } else if payload_len == 127 {
        if buf.len() < 10 {
            return Ok(None);
        }
        let mut arr = [0u8; 8];
        arr.copy_from_slice(&buf[2..10]);
        payload_len = u64::from_be_bytes(arr);
        header_len = 10;
    }

    if payload_len > MAX_MESSAGE_SIZE as u64 {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "WebSocket frame exceeds maximum size",
        ));
    }

    let mask_len = if masked { 4 } else { 0 };
    let total = header_len + mask_len + payload_len as usize;
    if buf.len() < total {
        return Ok(None);
    }

    let mut payload = buf[header_len + mask_len..total].to_vec();
    if masked {
        let mask = [
            buf[header_len],
            buf[header_len + 1],
            buf[header_len + 2],
            buf[header_len + 3],
        ];
        for (i, byte) in payload.iter_mut().enumerate() {
            *byte ^= mask[i & 3];
        }
    }

    buf.drain(..total);
    Ok(Some((fin, opcode, payload)))
}

fn find_subsequence(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn websocket_accept_key_matches_rfc6455_vector() {
        assert_eq!(
            websocket_accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }

    #[test]
    fn parses_masked_ws_frame_roundtrip() {
        let payload = b"{\"protocol\":\"json\",\"version\":1}\x1e";
        let mask = [0x12u8, 0x34, 0x56, 0x78];
        let mut frame = vec![0x81, 0x80 | (payload.len() as u8)];
        frame.extend_from_slice(&mask);
        for (i, b) in payload.iter().enumerate() {
            frame.push(b ^ mask[i & 3]);
        }
        let (fin, opcode, decoded) = try_parse_ws_frame(&mut frame).unwrap().unwrap();
        assert!(fin);
        assert_eq!(opcode, 0x1);
        assert_eq!(decoded, payload);
        assert!(frame.is_empty());
    }
}
