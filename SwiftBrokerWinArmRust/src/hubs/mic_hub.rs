use serde_json::Value;
use std::sync::{Arc, Mutex};

use crate::audio::recorder::AudioRecorderService;
use crate::hubs::{arg_audio_file, arg_bool, arg_i32, arg_string, HubInvocationOutcome, SignalRHub};

pub struct MicHub {
    recorder: Arc<AudioRecorderService>,
    last_connection_id: Mutex<Option<String>>,
}

impl MicHub {
    pub fn new(recorder: Arc<AudioRecorderService>) -> Self {
        Self {
            recorder,
            last_connection_id: Mutex::new(None),
        }
    }
}

impl SignalRHub for MicHub {
    fn on_connected(&self, connection_id: &str) {
        if let Ok(mut guard) = self.last_connection_id.lock() {
            *guard = Some(connection_id.to_string());
        }
        eprintln!("MicHub: client connected ({connection_id})");
    }

    fn on_disconnected(&self, connection_id: &str) {
        eprintln!("MicHub: client disconnected ({connection_id})");
    }

    fn invoke(
        &self,
        target: &str,
        arguments: &[Value],
        connection_id: &str,
    ) -> HubInvocationOutcome {
        match target.to_ascii_lowercase().as_str() {
            "clearconnections" => {
                if let Ok(mut guard) = self.last_connection_id.lock() {
                    *guard = None;
                }
                HubInvocationOutcome::Void
            }

            "getmicconnectionid" => {
                let id = self
                    .last_connection_id
                    .lock()
                    .ok()
                    .and_then(|g| g.clone())
                    .unwrap_or_else(|| connection_id.to_string());
                HubInvocationOutcome::Json(Value::String(id))
            }

            "getrecordingdevices" => {
                let devices = self.recorder.get_recording_devices();
                HubInvocationOutcome::Json(serde_json::to_value(devices).unwrap_or(Value::Array(vec![])))
            }

            "setrecordingdevice" => {
                let device_id = arg_i32(arguments, 0, 0);
                self.recorder.set_recording_device(device_id);
                HubInvocationOutcome::Void
            }

            "beginrecording" => {
                let device_id = arg_i32(arguments, 0, 0);
                let is_overwrite = arg_bool(arguments, 1, false);
                match self.recorder.begin_recording(device_id, is_overwrite) {
                    Ok(rx) => HubInvocationOutcome::Stream(rx),
                    Err(err) => HubInvocationOutcome::Error(err),
                }
            }

            "stoprecording" => {
                self.recorder.stop_recording();
                HubInvocationOutcome::Void
            }

            "getchannel" => HubInvocationOutcome::Stream(self.recorder.get_channel()),

            "isrecording" => HubInvocationOutcome::Json(Value::Bool(self.recorder.is_recording())),

            "setoverwrite" => {
                let mode = arg_bool(arguments, 0, false);
                self.recorder.set_overwrite(mode);
                HubInvocationOutcome::Void
            }

            "isoverwrite" => HubInvocationOutcome::Json(Value::Bool(self.recorder.is_overwrite())),

            "getlength" => HubInvocationOutcome::Json(Value::from(self.recorder.get_length())),

            "getposition" => HubInvocationOutcome::Json(Value::from(self.recorder.get_position())),

            "setposition" => {
                let pos = arg_i32(arguments, 0, 0);
                self.recorder.set_position(pos);
                HubInvocationOutcome::Void
            }

            "getnextchunk" => {
                let chunk = self.recorder.get_next_chunk();
                HubInvocationOutcome::Json(serde_json::to_value(chunk).unwrap_or(Value::Null))
            }

            "getfullrecord" => {
                let file = self.recorder.get_full_record();
                HubInvocationOutcome::Json(serde_json::to_value(file).unwrap_or(Value::Null))
            }

            "setaudio" => {
                let audio = arg_audio_file(arguments, 0);
                self.recorder.set_audio(audio);
                HubInvocationOutcome::Void
            }

            "getsha1" => HubInvocationOutcome::Json(Value::String(self.recorder.get_sha1())),

            "clearcache" => {
                self.recorder.clear_cache();
                HubInvocationOutcome::Void
            }

            "setspeechmikerecording" => {
                // No SpeechMike hardware on laptop-mic-only ARM64 replacement; no-op.
                HubInvocationOutcome::Void
            }

            "setaudioname" => {
                let name = arg_string(arguments, 0);
                self.recorder.set_audio_key(Some(name));
                HubInvocationOutcome::Void
            }

            "setaudiowithname" => {
                let audio = arg_audio_file(arguments, 0);
                let name = arg_string(arguments, 1);
                self.recorder.set_audio_key(Some(name.clone()));
                self.recorder.set_audio(audio.clone());
                self.recorder.save_ram_audio(&name, audio);
                HubInvocationOutcome::Void
            }

            "setaudiocache" => {
                let name = arg_string(arguments, 0);
                self.recorder.set_audio_key(Some(name.clone()));
                self.recorder.save_ram_audio(&name, None);
                self.recorder.save_local_audio(&name);
                HubInvocationOutcome::Void
            }

            "getlocalaudiolength" => {
                let name = arg_string(arguments, 0);
                HubInvocationOutcome::Json(Value::from(self.recorder.get_local_audio_length(&name)))
            }

            "getramaudiolength" => {
                let name = arg_string(arguments, 0);
                HubInvocationOutcome::Json(Value::from(self.recorder.get_ram_audio_length(&name)))
            }

            "getramaudio" => {
                let name = arg_string(arguments, 0);
                match self.recorder.get_ram_audio(&name) {
                    Some(file) => {
                        HubInvocationOutcome::Json(serde_json::to_value(file).unwrap_or(Value::Null))
                    }
                    None => HubInvocationOutcome::Json(Value::Null),
                }
            }

            "getstoredaudio" => {
                let name = arg_string(arguments, 0);
                match self.recorder.get_stored_audio(&name) {
                    Some(file) => {
                        HubInvocationOutcome::Json(serde_json::to_value(file).unwrap_or(Value::Null))
                    }
                    None => HubInvocationOutcome::Json(Value::Null),
                }
            }

            "deletestoredaudio" => {
                let name = arg_string(arguments, 0);
                self.recorder.delete_stored_audio(&name);
                HubInvocationOutcome::Void
            }

            "emergencystorewithlength" => {
                let url = arg_string(arguments, 0);
                let auth_token = arg_string(arguments, 1);
                let file = self.recorder.get_full_record();
                if file.data.is_empty() || url.trim().is_empty() {
                    return HubInvocationOutcome::Void;
                }
                HubInvocationOutcome::AsyncTask(Box::pin(async move {
                    let result = tokio::task::spawn_blocking(move || {
                        let mut req = ureq::post(&url).header("Content-Type", "audio/ogg");
                        if !auth_token.trim().is_empty() {
                            req = req.header("Authorization", &format!("Bearer {auth_token}"));
                        }
                        req.send(&file.data[..])
                            .map(|_| None)
                            .map_err(|e| e.to_string())
                    })
                    .await;

                    match result {
                        Ok(r) => r,
                        Err(e) => Err(e.to_string()),
                    }
                }))
            }

            _ => HubInvocationOutcome::Error(format!("Method '{target}' does not exist on MicHub.")),
        }
    }
}
