use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RecordingDevice {
    pub id: i32,
    pub name: String,
    pub guid: String,
    pub channels: i32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioFile {
    pub length: i32,
    pub data: Vec<u8>,
}

impl AudioFile {
    /// Parses an `AudioFile` from either camelCase (`length`/`data`) or PascalCase
    /// (`Length`/`Data`) JSON, accepting either base64 strings or byte arrays for `data`.
    pub fn from_json_value(value: &Value) -> Option<Self> {
        let obj = value.as_object()?;
        let length = obj
            .get("length")
            .or_else(|| obj.get("Length"))
            .and_then(|v| {
                v.as_i64()
                    .or_else(|| v.as_f64().map(|f| f as i64))
                    .or_else(|| v.as_str().and_then(|s| s.parse::<i64>().ok()))
            })
            .unwrap_or(0) as i32;

        let raw_data = obj.get("data").or_else(|| obj.get("Data"))?;
        let data = match raw_data {
            Value::String(s) => BASE64.decode(s).ok()?,
            Value::Array(arr) => arr
                .iter()
                .filter_map(|item| item.as_i64().map(|n| n.clamp(0, 255) as u8))
                .collect(),
            _ => return None,
        };

        Some(Self { length, data })
    }
}

impl Serialize for AudioFile {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        struct Wire<'a> {
            length: i32,
            data: String,
            #[serde(skip)]
            _phantom: std::marker::PhantomData<&'a ()>,
        }
        Wire {
            length: self.length,
            data: BASE64.encode(&self.data),
            _phantom: std::marker::PhantomData,
        }
        .serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for AudioFile {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = Value::deserialize(deserializer)?;
        AudioFile::from_json_value(&value)
            .ok_or_else(|| serde::de::Error::custom("invalid AudioFile payload"))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioChunk {
    pub start_position: i32,
    pub end_position: i32,
    pub frames: Vec<Vec<u8>>,
}

impl Serialize for AudioChunk {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct Wire {
            start_position: i32,
            end_position: i32,
            frames: Vec<String>,
        }
        Wire {
            start_position: self.start_position,
            end_position: self.end_position,
            frames: self.frames.iter().map(|f| BASE64.encode(f)).collect(),
        }
        .serialize(serializer)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VolumeDto {
    pub volume: i32,
    pub length: i32,
    pub position: i32,
    pub is_recording: bool,
    pub is_speechmike: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ServerStatus {
    pub name: String,
    pub architecture: String,
    pub status: String,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn audio_file_accepts_camel_and_pascal_case() {
        let v1 = serde_json::json!({ "length": 120, "data": BASE64.encode([1u8, 2, 3]) });
        let f1 = AudioFile::from_json_value(&v1).unwrap();
        assert_eq!(f1.length, 120);
        assert_eq!(f1.data, vec![1, 2, 3]);

        let v2 = serde_json::json!({ "Length": 240, "Data": [4, 5, 6] });
        let f2 = AudioFile::from_json_value(&v2).unwrap();
        assert_eq!(f2.length, 240);
        assert_eq!(f2.data, vec![4, 5, 6]);
    }
}
