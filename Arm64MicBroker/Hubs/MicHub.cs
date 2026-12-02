using System.Net.Http.Headers;
using System.Threading.Channels;
using Arm64MicBroker.Models;
using Arm64MicBroker.Services;
using Microsoft.AspNetCore.SignalR;

namespace Arm64MicBroker.Hubs;

public class MicHub : Hub
{
    private readonly AudioRecorderService _recorder;
    private readonly ILogger<MicHub> _logger;
    private static string? _lastConnectionId;

    public MicHub(AudioRecorderService recorder, ILogger<MicHub> logger)
    {
        _recorder = recorder;
        _logger = logger;
    }

    public override Task OnConnectedAsync()
    {
        _lastConnectionId = Context.ConnectionId;
        _logger.LogInformation("MicHub: client connected ({ConnectionId})", Context.ConnectionId);
        return base.OnConnectedAsync();
    }

    public override Task OnDisconnectedAsync(Exception? exception)
    {
        _logger.LogInformation("MicHub: client disconnected ({ConnectionId})", Context.ConnectionId);
        return base.OnDisconnectedAsync(exception);
    }

    public void ClearConnections() => _lastConnectionId = null;

    public string GetMicConnectionId() => _lastConnectionId ?? Context.ConnectionId;

    public List<RecordingDevice> GetRecordingDevices() => _recorder.GetRecordingDevices();

    public void SetRecordingDevice(int deviceId) => _recorder.SetRecordingDevice(deviceId);

    public ChannelReader<VolumeDto> BeginRecording(int deviceId, bool isOverwrite) =>
        _recorder.BeginRecording(deviceId, isOverwrite);

    public void StopRecording() => _recorder.StopRecording();

    public ChannelReader<VolumeDto> GetChannel() => _recorder.GetChannel();

    public bool IsRecording() => _recorder.IsRecording;

    public void SetOverwrite(bool mode) => _recorder.IsOverwrite = mode;

    public bool IsOverwrite() => _recorder.IsOverwrite;

    public int GetLength() => _recorder.GetLength();

    public int GetPosition() => _recorder.GetPosition();

    public void SetPosition(int position) => _recorder.SetPosition(position);

    public AudioChunk GetNextChunk() => _recorder.GetNextChunk();

    public AudioFile GetFullRecord() => _recorder.GetFullRecord();

    public void SetAudio(AudioFile audio) => _recorder.SetAudio(audio);

    public string GetSha1() => _recorder.GetSha1();

    public void ClearCache() => _recorder.ClearCache();

    public void SetSpeechmikeRecording(bool enabled)
    {
        // No SpeechMike hardware on ARM64 replacement; no-op for compatibility.
    }

    public void SetAudioName(string audioName) => _recorder.AudioKey = audioName;

    public void SetAudioWithName(AudioFile audio, string audioName)
    {
        _recorder.AudioKey = audioName;
        _recorder.SetAudio(audio);
        _recorder.SaveRamAudio(audioName, audio);
    }

    public void SetAudioCache(string audioName)
    {
        _recorder.AudioKey = audioName;
        _recorder.SaveRamAudio(audioName);
        _recorder.SaveLocalAudio(audioName);
    }

    public int GetLocalAudioLength(string audioName) => _recorder.GetLocalAudioLength(audioName);

    public int GetRamAudioLength(string audioName) => _recorder.GetRamAudioLength(audioName);

    public AudioFile? GetRamAudio(string audioName) => _recorder.GetRamAudio(audioName);

    public AudioFile? GetStoredAudio(string audioName) => _recorder.GetStoredAudio(audioName);

    public void DeleteStoredAudio(string audioName) => _recorder.DeleteStoredAudio(audioName);

    public async Task EmergencyStoreWithLength(string url, string authToken)
    {
        var file = _recorder.GetFullRecord();
        if (file.Data.Length == 0 || string.IsNullOrWhiteSpace(url)) return;

        using var http = new HttpClient();
        if (!string.IsNullOrWhiteSpace(authToken))
        {
            http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", authToken);
        }
        using var content = new ByteArrayContent(file.Data);
        content.Headers.ContentType = new MediaTypeHeaderValue("audio/ogg");
        await http.PostAsync(url, content);
    }
}
