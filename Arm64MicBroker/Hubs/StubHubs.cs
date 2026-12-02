using Microsoft.AspNetCore.SignalR;

namespace Arm64MicBroker.Hubs;

/// <summary>
/// Stub SignalR hubs for hardware peripherals not used on the laptop-mic-only ARM64 broker.
/// Prevents 404 errors if the Swift web client probes /spmhub, /pedalhub, or /dvrhub.
/// </summary>
public class SpmHub : Hub
{
    public string GetDeviceName() => string.Empty;
    public void SetSpeechmikeRecording(bool enabled) { }
}

public class PedalHub : Hub
{
    public string GetDeviceName() => string.Empty;
}

public class DvrHub : Hub
{
    public object[] GetConnectedDevices() => Array.Empty<object>();
    public object[] GetAudioFiles() => Array.Empty<object>();
    public string GetFileContent(string filePath) => string.Empty;
    public bool RemoveFile(string filePath) => false;
}
