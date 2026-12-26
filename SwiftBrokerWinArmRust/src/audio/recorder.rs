use opus2::{Application, Channels, Encoder};
use sha1::{Digest, Sha1};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use tokio::sync::broadcast;

use crate::audio::ogg_opus::{self, DEFAULT_PRE_SKIP, FRAME_SAMPLES, SAMPLE_RATE};
use crate::models::{AudioChunk, AudioFile, RecordingDevice, VolumeDto};

pub const FRAME_SIZE_MS: i32 = 20;
const VOLUME_CHANNEL_CAPACITY: usize = 64;

struct RecorderState {
    frames: Vec<Vec<u8>>,
    pcm_carryover: Vec<i16>,
    position_frames: usize,
    last_chunk_frame: usize,
    is_recording: bool,
    is_overwrite: bool,
    current_device_id: Option<i32>,
    audio_key: Option<String>,
    volume_tx: broadcast::Sender<VolumeDto>,
    encoder: Option<Encoder>,
    encode_buf: Vec<u8>,
}

pub struct AudioRecorderService {
    state: Mutex<RecorderState>,
    ram_storage: Mutex<HashMap<String, AudioFile>>,
    local_storage_dir: PathBuf,
    #[cfg(any(windows, all(target_os = "linux", feature = "linux-audio")))]
    active_stream: Mutex<Option<SendStream>>,
}

#[cfg(any(windows, all(target_os = "linux", feature = "linux-audio")))]
struct SendStream(cpal::Stream);

#[cfg(any(windows, all(target_os = "linux", feature = "linux-audio")))]
unsafe impl Send for SendStream {}

impl AudioRecorderService {
    pub fn new() -> Arc<Self> {
        let local_storage_dir = default_cache_dir();
        let _ = std::fs::create_dir_all(&local_storage_dir);

        let (volume_tx, _) = broadcast::channel(VOLUME_CHANNEL_CAPACITY);
        let encoder = Encoder::new(SAMPLE_RATE, Channels::Mono, Application::Voip).ok();

        Arc::new(Self {
            state: Mutex::new(RecorderState {
                frames: Vec::new(),
                pcm_carryover: Vec::new(),
                position_frames: 0,
                last_chunk_frame: 0,
                is_recording: false,
                is_overwrite: false,
                current_device_id: None,
                audio_key: None,
                volume_tx,
                encoder,
                encode_buf: vec![0u8; 4000],
            }),
            ram_storage: Mutex::new(HashMap::new()),
            local_storage_dir,
            #[cfg(any(windows, all(target_os = "linux", feature = "linux-audio")))]
            active_stream: Mutex::new(None),
        })
    }

    pub fn is_recording(&self) -> bool {
        self.state.lock().map(|s| s.is_recording).unwrap_or(false)
    }

    pub fn is_overwrite(&self) -> bool {
        self.state.lock().map(|s| s.is_overwrite).unwrap_or(false)
    }

    pub fn set_overwrite(&self, mode: bool) {
        if let Ok(mut s) = self.state.lock() {
            s.is_overwrite = mode;
        }
    }

    pub fn set_audio_key(&self, key: Option<String>) {
        if let Ok(mut s) = self.state.lock() {
            s.audio_key = key;
        }
    }

    #[cfg(any(windows, all(target_os = "linux", feature = "linux-audio")))]
    pub fn get_recording_devices(&self) -> Vec<RecordingDevice> {
        use cpal::traits::{DeviceTrait, HostTrait};
        let host = cpal::default_host();
        let devices = match host.input_devices() {
            Ok(d) => d,
            Err(_) => return Vec::new(),
        };
        let mut out = Vec::new();
        for (idx, device) in devices.enumerate() {
            let name = device
                .name()
                .unwrap_or_else(|_| format!("Microphone {}", idx + 1));
            let channels = device
                .default_input_config()
                .map(|c| c.channels() as i32)
                .unwrap_or(1);
            let guid = stable_guid_for_name(&name);
            out.push(RecordingDevice {
                id: idx as i32,
                name,
                guid,
                channels,
            });
        }
        out
    }

    #[cfg(not(any(windows, all(target_os = "linux", feature = "linux-audio"))))]
    pub fn get_recording_devices(&self) -> Vec<RecordingDevice> {
        vec![]
    }

    pub fn set_recording_device(&self, device_id: i32) {
        let should_stop = {
            let mut s = match self.state.lock() {
                Ok(g) => g,
                Err(_) => return,
            };
            let stop = s.is_recording && s.current_device_id != Some(device_id);
            s.current_device_id = Some(device_id);
            stop
        };
        if should_stop {
            self.stop_recording();
        }
        eprintln!("SetRecordingDevice called {device_id}");
    }

    pub fn get_channel(&self) -> broadcast::Receiver<VolumeDto> {
        let s = self.state.lock().unwrap();
        s.volume_tx.subscribe()
    }

    #[cfg(any(windows, all(target_os = "linux", feature = "linux-audio")))]
    pub fn begin_recording(
        self: &Arc<Self>,
        device_id: i32,
        is_overwrite: bool,
    ) -> Result<broadcast::Receiver<VolumeDto>, String> {
        use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
        use cpal::SampleFormat;

        self.stop_recording();

        let host = cpal::default_host();
        let devices: Vec<_> = host
            .input_devices()
            .map_err(|e| format!("Failed to enumerate recording devices: {e}"))?
            .collect();
        if devices.is_empty() {
            return Err("No audio recording devices found.".to_string());
        }
        let safe_idx = if device_id >= 0 && (device_id as usize) < devices.len() {
            device_id as usize
        } else {
            0
        };
        let device = &devices[safe_idx];
        let config = device
            .default_input_config()
            .map_err(|e| format!("Failed to query input device config: {e}"))?;

        let input_rate = config.sample_rate().0;
        let input_channels = config.channels() as usize;
        let sample_format = config.sample_format();
        let stream_config: cpal::StreamConfig = config.into();

        let rx = {
            let mut s = self
                .state
                .lock()
                .map_err(|_| "Recorder lock poisoned".to_string())?;
            s.current_device_id = Some(safe_idx as i32);
            s.is_overwrite = is_overwrite;
            s.pcm_carryover.clear();
            let (tx, rx) = broadcast::channel(VOLUME_CHANNEL_CAPACITY);
            s.volume_tx = tx;
            s.is_recording = true;
            rx
        };

        let recorder = Arc::clone(self);
        let err_fn = |err| eprintln!("WASAPI capture error: {err}");

        let stream = match sample_format {
            SampleFormat::I16 => device.build_input_stream(
                &stream_config,
                move |data: &[i16], _| {
                    let mono = downmix_and_resample_i16(data, input_channels, input_rate);
                    recorder.ingest_pcm_mono_48k(&mono);
                },
                err_fn,
                None,
            ),
            SampleFormat::F32 => device.build_input_stream(
                &stream_config,
                move |data: &[f32], _| {
                    let i16_data: Vec<i16> = data
                        .iter()
                        .map(|&v| (v.clamp(-1.0, 1.0) * 32767.0) as i16)
                        .collect();
                    let mono = downmix_and_resample_i16(&i16_data, input_channels, input_rate);
                    recorder.ingest_pcm_mono_48k(&mono);
                },
                err_fn,
                None,
            ),
            SampleFormat::U16 => device.build_input_stream(
                &stream_config,
                move |data: &[u16], _| {
                    let i16_data: Vec<i16> =
                        data.iter().map(|&v| (v as i32 - 32768) as i16).collect();
                    let mono = downmix_and_resample_i16(&i16_data, input_channels, input_rate);
                    recorder.ingest_pcm_mono_48k(&mono);
                },
                err_fn,
                None,
            ),
            other => {
                self.stop_recording();
                return Err(format!("Unsupported audio sample format: {other:?}"));
            }
        }
        .map_err(|e| {
            self.stop_recording();
            format!("Failed to open WASAPI input stream: {e}")
        })?;

        stream.play().map_err(|e| {
            self.stop_recording();
            format!("Failed to start WASAPI input stream: {e}")
        })?;

        if let Ok(mut guard) = self.active_stream.lock() {
            *guard = Some(SendStream(stream));
        }

        eprintln!("BeginRecording started on device {safe_idx}, isOverwrite={is_overwrite}");
        Ok(rx)
    }

    #[cfg(not(any(windows, all(target_os = "linux", feature = "linux-audio"))))]
    pub fn begin_recording(
        self: &Arc<Self>,
        _device_id: i32,
        _is_overwrite: bool,
    ) -> Result<broadcast::Receiver<VolumeDto>, String> {
        Err("WASAPI audio capture is only available on Windows.".to_string())
    }

    pub fn stop_recording(&self) {
        #[cfg(any(windows, all(target_os = "linux", feature = "linux-audio")))]
        {
            if let Ok(mut guard) = self.active_stream.lock() {
                drop(guard.take());
            }
        }
        if let Ok(mut s) = self.state.lock() {
            if !s.is_recording {
                return;
            }
            s.is_recording = false;
            // Replace sender so existing stream receivers observe `RecvError::Closed` and finish.
            let (new_tx, _) = broadcast::channel(VOLUME_CHANNEL_CAPACITY);
            s.volume_tx = new_tx;
            eprintln!(
                "StopRecording completed. Total length: {}ms",
                s.frames.len() as i32 * FRAME_SIZE_MS
            );
        }
    }

    pub fn get_length(&self) -> i32 {
        self.state
            .lock()
            .map(|s| s.frames.len() as i32 * FRAME_SIZE_MS)
            .unwrap_or(0)
    }

    pub fn get_position(&self) -> i32 {
        self.state
            .lock()
            .map(|s| s.position_frames as i32 * FRAME_SIZE_MS)
            .unwrap_or(0)
    }

    pub fn set_position(&self, position_ms: i32) {
        if let Ok(mut s) = self.state.lock() {
            if s.is_recording {
                return;
            }
            let frame = (position_ms.max(0) / FRAME_SIZE_MS) as usize;
            s.position_frames = frame.min(s.frames.len());
        }
    }

    pub fn get_next_chunk(&self) -> AudioChunk {
        let mut s = self.state.lock().unwrap();
        let start = s.last_chunk_frame;
        let end = s.frames.len();
        let frames = s.frames[start..end].to_vec();
        s.last_chunk_frame = end;
        AudioChunk {
            start_position: start as i32 * FRAME_SIZE_MS,
            end_position: end as i32 * FRAME_SIZE_MS,
            frames,
        }
    }

    pub fn get_full_record(&self) -> AudioFile {
        let frames = self.state.lock().unwrap().frames.clone();
        let data = ogg_opus::mux(&frames, DEFAULT_PRE_SKIP);
        AudioFile {
            length: frames.len() as i32 * FRAME_SIZE_MS,
            data,
        }
    }

    pub fn set_audio(&self, audio: Option<AudioFile>) {
        let file = match audio {
            Some(f) if !f.data.is_empty() => f,
            _ => {
                self.clear_cache();
                return;
            }
        };

        let packets = ogg_opus::demux(&file.data)
            .map(|s| s.packets)
            .unwrap_or_default();

        if let Ok(mut s) = self.state.lock() {
            s.frames = packets;
            s.position_frames = s.frames.len();
            s.last_chunk_frame = 0;
        }
    }

    pub fn get_sha1(&self) -> String {
        let s = self.state.lock().unwrap();
        let mut hasher = Sha1::new();
        for frame in &s.frames {
            hasher.update(frame);
        }
        let digest = hasher.finalize();
        let mut hex = String::with_capacity(digest.len() * 2);
        for byte in digest {
            hex.push_str(&format!("{byte:02x}"));
        }
        hex
    }

    pub fn clear_cache(&self) {
        if let Ok(mut s) = self.state.lock() {
            s.frames.clear();
            s.pcm_carryover.clear();
            s.position_frames = 0;
            s.last_chunk_frame = 0;
        }
    }

    pub fn save_ram_audio(&self, audio_name: &str, audio: Option<AudioFile>) {
        let file = audio.unwrap_or_else(|| self.get_full_record());
        if let Ok(mut ram) = self.ram_storage.lock() {
            ram.insert(audio_name.to_string(), file);
        }
    }

    pub fn get_ram_audio_length(&self, audio_name: &str) -> i32 {
        self.ram_storage
            .lock()
            .ok()
            .and_then(|ram| ram.get(audio_name).map(|f| f.length))
            .unwrap_or(0)
    }

    pub fn get_ram_audio(&self, audio_name: &str) -> Option<AudioFile> {
        self.ram_storage
            .lock()
            .ok()
            .and_then(|ram| ram.get(audio_name).cloned())
    }

    pub fn save_local_audio(&self, audio_name: &str) {
        let file = self.get_full_record();
        let path = self.safe_audio_path(audio_name);
        let _ = std::fs::write(path, file.data);
    }

    pub fn get_local_audio_length(&self, audio_name: &str) -> i32 {
        let path = self.safe_audio_path(audio_name);
        match std::fs::read(path) {
            Ok(bytes) => ogg_opus::estimate_duration_ms(&bytes),
            Err(_) => 0,
        }
    }

    pub fn get_stored_audio(&self, audio_name: &str) -> Option<AudioFile> {
        let path = self.safe_audio_path(audio_name);
        let bytes = std::fs::read(path).ok()?;
        let length = ogg_opus::estimate_duration_ms(&bytes);
        Some(AudioFile {
            length,
            data: bytes,
        })
    }

    pub fn delete_stored_audio(&self, audio_name: &str) {
        let path = self.safe_audio_path(audio_name);
        let _ = std::fs::remove_file(path);
        if let Ok(mut ram) = self.ram_storage.lock() {
            ram.remove(audio_name);
        }
    }

    #[cfg_attr(not(any(windows, test)), allow(dead_code))]
    pub fn ingest_pcm_mono_48k(&self, samples: &[i16]) {
        if samples.is_empty() {
            return;
        }

        let max_abs = samples
            .iter()
            .map(|&s| (s as i32).unsigned_abs())
            .max()
            .unwrap_or(0);
        let volume = ((max_abs as f64 / 32768.0) * 100.0).round() as i32;

        let dto_and_tx = {
            let mut s = match self.state.lock() {
                Ok(g) => g,
                Err(_) => return,
            };
            if !s.is_recording {
                return;
            }
            s.pcm_carryover.extend_from_slice(samples);
            while s.pcm_carryover.len() >= FRAME_SAMPLES {
                let frame_pcm: Vec<i16> = s.pcm_carryover.drain(..FRAME_SAMPLES).collect();
                let encoded = {
                    let RecorderState {
                        encoder,
                        encode_buf,
                        ..
                    } = &mut *s;
                    match encoder {
                        Some(enc) => enc.encode(&frame_pcm, encode_buf).ok().map(|n| {
                            encode_buf[..n].to_vec()
                        }),
                        None => None,
                    }
                };
                if let Some(frame_bytes) = encoded {
                    if s.is_overwrite && s.position_frames < s.frames.len() {
                        let idx = s.position_frames;
                        s.frames[idx] = frame_bytes;
                    } else if s.position_frames < s.frames.len() {
                        let idx = s.position_frames;
                        s.frames.insert(idx, frame_bytes);
                    } else {
                        s.frames.push(frame_bytes);
                    }
                    s.position_frames += 1;
                }
            }

            let dto = VolumeDto {
                volume,
                length: s.frames.len() as i32 * FRAME_SIZE_MS,
                position: s.position_frames as i32 * FRAME_SIZE_MS,
                is_recording: true,
                is_speechmike: false,
            };
            (dto, s.volume_tx.clone())
        };

        let _ = dto_and_tx.1.send(dto_and_tx.0);
    }

    fn safe_audio_path(&self, audio_name: &str) -> PathBuf {
        let mut safe: String = audio_name
            .chars()
            .filter(|c| !matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|'))
            .collect();
        if safe.trim().is_empty() {
            safe = "audio".to_string();
        }
        self.local_storage_dir.join(format!("{safe}.opus"))
    }
}

fn default_cache_dir() -> PathBuf {
    #[cfg(windows)]
    {
        if let Some(local) = std::env::var_os("LOCALAPPDATA") {
            return PathBuf::from(local)
                .join("Dictate IT Device")
                .join("Arm64AudioCache");
        }
    }
    #[cfg(target_os = "linux")]
    {
        if let Some(xdg) = std::env::var_os("XDG_DATA_HOME") {
            return PathBuf::from(xdg)
                .join("swiftbroker")
                .join("audio_cache");
        }
        if let Some(home) = std::env::var_os("HOME") {
            return PathBuf::from(home)
                .join(".local")
                .join("share")
                .join("swiftbroker")
                .join("audio_cache");
        }
    }
    std::env::temp_dir()
        .join("Dictate IT Device")
        .join("Arm64AudioCache")
}

#[cfg(any(windows, all(target_os = "linux", feature = "linux-audio")))]
fn stable_guid_for_name(name: &str) -> String {
    let mut hasher = Sha1::new();
    hasher.update(name.as_bytes());
    let d = hasher.finalize();
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7],
        d[8], d[9], d[10], d[11], d[12], d[13], d[14], d[15]
    )
}

#[cfg(any(windows, all(target_os = "linux", feature = "linux-audio")))]
fn downmix_and_resample_i16(interleaved: &[i16], channels: usize, input_rate: u32) -> Vec<i16> {
    if interleaved.is_empty() || channels == 0 {
        return Vec::new();
    }
    let frames = interleaved.len() / channels;
    let mut mono = Vec::with_capacity(frames);
    for f in 0..frames {
        let mut sum: i32 = 0;
        for ch in 0..channels {
            sum += interleaved[f * channels + ch] as i32;
        }
        mono.push((sum / channels as i32) as i16);
    }
    if input_rate == SAMPLE_RATE || mono.is_empty() {
        return mono;
    }
    // Simple linear resampling to 48 kHz mono
    let ratio = input_rate as f64 / SAMPLE_RATE as f64;
    let out_len = ((mono.len() as f64) / ratio).round().max(1.0) as usize;
    let mut out = Vec::with_capacity(out_len);
    for i in 0..out_len {
        let src_pos = i as f64 * ratio;
        let idx = src_pos.floor() as usize;
        if idx + 1 < mono.len() {
            let frac = src_pos - idx as f64;
            let s0 = mono[idx] as f64;
            let s1 = mono[idx + 1] as f64;
            out.push((s0 + (s1 - s0) * frac).round().clamp(-32768.0, 32767.0) as i16);
        } else {
            out.push(*mono.last().unwrap());
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opus_encode_and_ogg_roundtrip_updates_length_and_cache() {
        let rec = AudioRecorderService::new();
        {
            let mut s = rec.state.lock().unwrap();
            s.is_recording = true;
        }
        // Feed 2 frames (40 ms) of 440 Hz sine wave at 48 kHz
        let pcm: Vec<i16> = (0..(FRAME_SAMPLES * 2))
            .map(|i| {
                let t = i as f64 / SAMPLE_RATE as f64;
                ((t * 440.0 * std::f64::consts::TAU).sin() * 12000.0) as i16
            })
            .collect();
        rec.ingest_pcm_mono_48k(&pcm);
        rec.stop_recording();

        assert_eq!(rec.get_length(), 40);
        assert_eq!(rec.get_position(), 40);
        let sha1 = rec.get_sha1();
        assert_eq!(sha1.len(), 40);

        let full = rec.get_full_record();
        assert_eq!(full.length, 40);
        assert_eq!(&full.data[..4], b"OggS");
        assert_eq!(ogg_opus::estimate_duration_ms(&full.data), 40);

        let key = format!("test_{}", uuid::Uuid::new_v4().simple());
        rec.save_ram_audio(&key, None);
        assert_eq!(rec.get_ram_audio_length(&key), 40);
        rec.save_local_audio(&key);
        assert_eq!(rec.get_local_audio_length(&key), 40);
        rec.delete_stored_audio(&key);
        assert_eq!(rec.get_local_audio_length(&key), 0);
        assert_eq!(rec.get_ram_audio_length(&key), 0);
    }
}
