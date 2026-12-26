#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

mod audio;
mod hubs;
mod models;
mod server;
mod tray;

use std::sync::Arc;
use tokio::sync::watch;

use crate::audio::recorder::AudioRecorderService;
use crate::server::SignalRServer;

const DEFAULT_HOST: &str = "127.0.0.1";
const DEFAULT_PORT: u16 = 5000;

fn main() {
    let port: u16 = std::env::var("SWIFTBROKER_PORT")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(DEFAULT_PORT);

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(r) => r,
        Err(err) => {
            tray::show_error_dialog(&format!(
                "Could not initialize async runtime:\n\n{err}"
            ));
            return;
        }
    };

    let (listener, local_addr) = match rt.block_on(SignalRServer::bind(DEFAULT_HOST, port)) {
        Ok(res) => res,
        Err(err) => {
            tray::show_error_dialog(&format!(
                "Could not start SwiftBrokerWinArmRust:\n\n{err}\n\nMake sure no other DeviceBroker is using port {port}."
            ));
            return;
        }
    };

    let recorder = AudioRecorderService::new();
    let server = Arc::new(SignalRServer::new(Arc::clone(&recorder)));
    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    eprintln!("SwiftBrokerWinArmRust listening on http://{local_addr}");

    let server_handle = rt.spawn(async move {
        server.run(listener, shutdown_rx).await;
    });

    tray::run_tray(Box::new(move || {
        recorder.stop_recording();
        let _ = shutdown_tx.send(true);
    }));

    let _ = rt.block_on(server_handle);
}
