pub mod mic_hub;
pub mod stub_hubs;

use serde_json::Value;
use std::future::Future;
use std::pin::Pin;
use tokio::sync::broadcast;

use crate::models::{AudioFile, VolumeDto};

pub type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + Send + 'static>>;

pub enum HubInvocationOutcome {
    Void,
    Json(Value),
    Stream(broadcast::Receiver<VolumeDto>),
    AsyncTask(BoxFuture<Result<Option<Value>, String>>),
    Error(String),
}

pub trait SignalRHub: Send + Sync {
    fn on_connected(&self, _connection_id: &str) {}
    fn on_disconnected(&self, _connection_id: &str) {}
    fn invoke(
        &self,
        target: &str,
        arguments: &[Value],
        connection_id: &str,
    ) -> HubInvocationOutcome;
}

pub fn arg_i32(args: &[Value], idx: usize, default: i32) -> i32 {
    args.get(idx)
        .and_then(|v| {
            v.as_i64()
                .or_else(|| v.as_f64().map(|f| f as i64))
                .or_else(|| v.as_str().and_then(|s| s.parse::<i64>().ok()))
        })
        .map(|n| n as i32)
        .unwrap_or(default)
}

pub fn arg_bool(args: &[Value], idx: usize, default: bool) -> bool {
    args.get(idx)
        .and_then(|v| {
            v.as_bool().or_else(|| {
                v.as_i64().map(|n| n != 0).or_else(|| {
                    v.as_str().and_then(|s| match s.to_ascii_lowercase().as_str() {
                        "true" | "1" | "yes" => Some(true),
                        "false" | "0" | "no" => Some(false),
                        _ => None,
                    })
                })
            })
        })
        .unwrap_or(default)
}

pub fn arg_string(args: &[Value], idx: usize) -> String {
    args.get(idx)
        .and_then(|v| v.as_str())
        .unwrap_or_default()
        .to_string()
}

pub fn arg_audio_file(args: &[Value], idx: usize) -> Option<AudioFile> {
    args.get(idx).and_then(AudioFile::from_json_value)
}
