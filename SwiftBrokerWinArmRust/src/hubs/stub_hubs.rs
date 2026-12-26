use serde_json::Value;

use crate::hubs::{HubInvocationOutcome, SignalRHub};

pub struct SpmHub;

impl SignalRHub for SpmHub {
    fn invoke(
        &self,
        target: &str,
        _arguments: &[Value],
        _connection_id: &str,
    ) -> HubInvocationOutcome {
        match target.to_ascii_lowercase().as_str() {
            "getdevicename" => HubInvocationOutcome::Json(Value::String(String::new())),
            "setspeechmikerecording" => HubInvocationOutcome::Void,
            _ => HubInvocationOutcome::Error(format!("Method '{target}' does not exist on SpmHub.")),
        }
    }
}

pub struct PedalHub;

impl SignalRHub for PedalHub {
    fn invoke(
        &self,
        target: &str,
        _arguments: &[Value],
        _connection_id: &str,
    ) -> HubInvocationOutcome {
        match target.to_ascii_lowercase().as_str() {
            "getdevicename" => HubInvocationOutcome::Json(Value::String(String::new())),
            _ => {
                HubInvocationOutcome::Error(format!("Method '{target}' does not exist on PedalHub."))
            }
        }
    }
}

pub struct DvrHub;

impl SignalRHub for DvrHub {
    fn invoke(
        &self,
        target: &str,
        _arguments: &[Value],
        _connection_id: &str,
    ) -> HubInvocationOutcome {
        match target.to_ascii_lowercase().as_str() {
            "getconnecteddevices" => HubInvocationOutcome::Json(Value::Array(vec![])),
            "getaudiofiles" => HubInvocationOutcome::Json(Value::Array(vec![])),
            "getfilecontent" => HubInvocationOutcome::Json(Value::String(String::new())),
            "removefile" => HubInvocationOutcome::Json(Value::Bool(false)),
            _ => HubInvocationOutcome::Error(format!("Method '{target}' does not exist on DvrHub.")),
        }
    }
}
