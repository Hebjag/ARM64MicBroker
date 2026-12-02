using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Threading.Channels;
using Arm64MicBroker.Models;
using Concentus;
using Concentus.Enums;
using Concentus.Oggfile;
using NAudio.Wave;

namespace Arm64MicBroker.Services;

/// <summary>
/// Manages laptop microphone capture via NAudio and Opus encoding/caching via Concentus
/// on native Windows ARM64, matching the DeviceBroker MicHub protocol.
/// </summary>
public sealed class AudioRecorderService : IDisposable
{
    public const int SampleRate = 48000;
    public const int Channels = 1;
    public const int FrameSizeMs = 20;
    public const int FrameSamples = SampleRate * FrameSizeMs / 1000; // 960 samples
    private const int BufferMilliseconds = 100;

    private readonly object _lock = new();
    private readonly List<byte[]> _frames = new();
    private readonly ConcurrentDictionary<string, AudioFile> _ramStorage = new();
    private readonly string _localStorageDir;
    private readonly ILogger<AudioRecorderService> _logger;

    private IOpusEncoder _encoder;
    private WaveInEvent? _waveIn;
    private Channel<VolumeDto> _volumeChannel;
    private readonly List<short> _pcmCarryover = new();
    private readonly byte[] _encodeBuffer = new byte[4000];

    private int _positionFrames;
    private int _lastChunkFrame;
    private bool _isRecording;
    private bool _isOverwrite;
    private int? _currentDeviceId;
    private string? _audioKey;

    public AudioRecorderService(ILogger<AudioRecorderService> logger)
    {
        _logger = logger;
        _encoder = OpusCodecFactory.CreateEncoder(SampleRate, Channels, OpusApplication.OPUS_APPLICATION_VOIP);
        _volumeChannel = CreateVolumeChannel();
        _localStorageDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Dictate IT Device",
            "Arm64AudioCache");
        Directory.CreateDirectory(_localStorageDir);
    }

    public bool IsRecording
    {
        get { lock (_lock) return _isRecording; }
    }

    public bool IsOverwrite
    {
        get { lock (_lock) return _isOverwrite; }
        set { lock (_lock) _isOverwrite = value; }
    }

    public string? AudioKey
    {
        get { lock (_lock) return _audioKey; }
        set { lock (_lock) _audioKey = value; }
    }

    public List<RecordingDevice> GetRecordingDevices()
    {
        var devices = new List<RecordingDevice>();
        int count = WaveInEvent.DeviceCount;
        for (int i = 0; i < count; i++)
        {
            var caps = WaveInEvent.GetCapabilities(i);
            devices.Add(new RecordingDevice
            {
                ID = i,
                Name = caps.ProductName,
                GUID = caps.ProductGuid,
                Channels = caps.Channels
            });
        }
        return devices;
    }

    public void SetRecordingDevice(int deviceId)
    {
        lock (_lock)
        {
            if (_isRecording && _currentDeviceId != deviceId)
            {
                StopRecordingInternal();
            }
            _currentDeviceId = deviceId;
            _logger.LogInformation("SetRecordingDevice called {DeviceId}", deviceId);
        }
    }

    public ChannelReader<VolumeDto> BeginRecording(int deviceId, bool isOverwrite)
    {
        lock (_lock)
        {
            if (_isRecording)
            {
                StopRecordingInternal();
            }

            _currentDeviceId = deviceId;
            _isOverwrite = isOverwrite;
            _pcmCarryover.Clear();
            _volumeChannel = CreateVolumeChannel();

            int count = WaveInEvent.DeviceCount;
            if (count == 0)
            {
                throw new InvalidOperationException("No audio recording devices found.");
            }

            int safeDeviceId = (deviceId >= 0 && deviceId < count) ? deviceId : 0;

            _waveIn = new WaveInEvent
            {
                DeviceNumber = safeDeviceId,
                WaveFormat = new WaveFormat(SampleRate, 16, Channels),
                BufferMilliseconds = BufferMilliseconds
            };
            _waveIn.DataAvailable += OnDataAvailable;
            _waveIn.RecordingStopped += OnRecordingStopped;
            _waveIn.StartRecording();
            _isRecording = true;

            _logger.LogInformation("BeginRecording started on device {DeviceId}, isOverwrite={IsOverwrite}", safeDeviceId, isOverwrite);
            return _volumeChannel.Reader;
        }
    }

    public ChannelReader<VolumeDto> GetChannel()
    {
        lock (_lock)
        {
            return _volumeChannel.Reader;
        }
    }

    public void StopRecording()
    {
        lock (_lock)
        {
            StopRecordingInternal();
        }
    }

    public int GetLength()
    {
        lock (_lock) return _frames.Count * FrameSizeMs;
    }

    public int GetPosition()
    {
        lock (_lock) return _positionFrames * FrameSizeMs;
    }

    public void SetPosition(int positionMs)
    {
        lock (_lock)
        {
            if (_isRecording)
            {
                _logger.LogDebug("SetPosition: Ignoring SetPosition while recording");
                return;
            }
            int frame = Math.Max(0, positionMs / FrameSizeMs);
            _positionFrames = Math.Min(frame, _frames.Count);
        }
    }

    public AudioChunk GetNextChunk()
    {
        lock (_lock)
        {
            int start = _lastChunkFrame;
            int end = _frames.Count;
            var chunkFrames = new List<byte[]>();
            for (int i = start; i < end; i++)
            {
                chunkFrames.Add(_frames[i]);
            }
            _lastChunkFrame = end;
            return new AudioChunk
            {
                StartPosition = start * FrameSizeMs,
                EndPosition = end * FrameSizeMs,
                Frames = chunkFrames
            };
        }
    }

    public AudioFile GetFullRecord()
    {
        lock (_lock)
        {
            return BuildOggOpusFile(_frames);
        }
    }

    public void SetAudio(AudioFile audio)
    {
        if (audio?.Data == null || audio.Data.Length == 0)
        {
            ClearCache();
            return;
        }

        // Decode Ogg/Opus back to PCM and re-encode into frame list so position/length/chunks stay consistent
        var newFrames = new List<byte[]>();
        using (var ms = new MemoryStream(audio.Data))
        {
            var decoder = OpusCodecFactory.CreateDecoder(SampleRate, Channels);
            var oggIn = new OpusOggReadStream(decoder, ms);
            var tempEncoder = OpusCodecFactory.CreateEncoder(SampleRate, Channels, OpusApplication.OPUS_APPLICATION_VOIP);
            var pcmBuffer = new List<short>();
            var outBuf = new byte[4000];

            while (oggIn.HasNextPacket)
            {
                short[]? packet = oggIn.DecodeNextPacket();
                if (packet != null && packet.Length > 0)
                {
                    pcmBuffer.AddRange(packet);
                    while (pcmBuffer.Count >= FrameSamples)
                    {
                        var framePcm = pcmBuffer.GetRange(0, FrameSamples).ToArray();
                        pcmBuffer.RemoveRange(0, FrameSamples);
                        int encodedLen = tempEncoder.Encode(framePcm.AsSpan(), FrameSamples, outBuf.AsSpan(), outBuf.Length);
                        var frameBytes = new byte[encodedLen];
                        Buffer.BlockCopy(outBuf, 0, frameBytes, 0, encodedLen);
                        newFrames.Add(frameBytes);
                    }
                }
            }
        }

        lock (_lock)
        {
            _frames.Clear();
            _frames.AddRange(newFrames);
            _positionFrames = _frames.Count;
            _lastChunkFrame = 0;
        }
    }

    public string GetSha1()
    {
        lock (_lock)
        {
            using var sha1 = SHA1.Create();
            using var ms = new MemoryStream();
            foreach (var frame in _frames)
            {
                ms.Write(frame, 0, frame.Length);
            }
            byte[] hash = sha1.ComputeHash(ms.ToArray());
            return BitConverter.ToString(hash).Replace("-", "").ToLowerInvariant();
        }
    }

    public void ClearCache()
    {
        lock (_lock)
        {
            _frames.Clear();
            _pcmCarryover.Clear();
            _positionFrames = 0;
            _lastChunkFrame = 0;
        }
    }

    public void SaveRamAudio(string audioName, AudioFile? audio = null)
    {
        var file = audio ?? GetFullRecord();
        _ramStorage[audioName] = file;
    }

    public int GetRamAudioLength(string audioName)
    {
        return _ramStorage.TryGetValue(audioName, out var f) ? f.Length : 0;
    }

    public AudioFile? GetRamAudio(string audioName)
    {
        return _ramStorage.TryGetValue(audioName, out var f) ? f : null;
    }

    public void SaveLocalAudio(string audioName)
    {
        var file = GetFullRecord();
        var path = GetSafeAudioPath(audioName);
        File.WriteAllBytes(path, file.Data);
    }

    public int GetLocalAudioLength(string audioName)
    {
        var path = GetSafeAudioPath(audioName);
        if (!File.Exists(path)) return 0;
        var bytes = File.ReadAllBytes(path);
        return EstimateOggDurationMs(bytes);
    }

    public AudioFile? GetStoredAudio(string audioName)
    {
        var path = GetSafeAudioPath(audioName);
        if (!File.Exists(path)) return null;
        var bytes = File.ReadAllBytes(path);
        return new AudioFile
        {
            Length = EstimateOggDurationMs(bytes),
            Data = bytes
        };
    }

    public void DeleteStoredAudio(string audioName)
    {
        var path = GetSafeAudioPath(audioName);
        if (File.Exists(path)) File.Delete(path);
        _ramStorage.TryRemove(audioName, out _);
    }

    private void StopRecordingInternal()
    {
        if (!_isRecording) return;
        _isRecording = false;
        try
        {
            _waveIn?.StopRecording();
        }
        catch (Exception ex)
        {
            _logger.LogWarning(ex, "Error stopping WaveInEvent");
        }
        finally
        {
            _waveIn?.Dispose();
            _waveIn = null;
            _volumeChannel.Writer.TryComplete();
        }
        _logger.LogInformation("StopRecording completed. Total length: {LengthMs}ms", _frames.Count * FrameSizeMs);
    }

    private void OnRecordingStopped(object? sender, StoppedEventArgs e)
    {
        if (e.Exception != null)
        {
            _logger.LogError(e.Exception, "WaveIn recording stopped with error");
        }
    }

    private void OnDataAvailable(object? sender, WaveInEventArgs e)
    {
        if (e.BytesRecorded <= 0) return;

        int sampleCount = e.BytesRecorded / 2;
        var samples = new short[sampleCount];
        Buffer.BlockCopy(e.Buffer, 0, samples, 0, e.BytesRecorded);

        // Peak volume 0..100
        int maxAbs = 0;
        for (int i = 0; i < sampleCount; i++)
        {
            int abs = Math.Abs((int)samples[i]);
            if (abs > maxAbs) maxAbs = abs;
        }
        int volume = (int)Math.Round(maxAbs / 32768.0 * 100.0);

        VolumeDto dto;
        lock (_lock)
        {
            if (!_isRecording) return;

            _pcmCarryover.AddRange(samples);
            while (_pcmCarryover.Count >= FrameSamples)
            {
                var framePcm = _pcmCarryover.GetRange(0, FrameSamples).ToArray();
                _pcmCarryover.RemoveRange(0, FrameSamples);

                int encodedLen = _encoder.Encode(framePcm.AsSpan(), FrameSamples, _encodeBuffer.AsSpan(), _encodeBuffer.Length);
                var frameBytes = new byte[encodedLen];
                Buffer.BlockCopy(_encodeBuffer, 0, frameBytes, 0, encodedLen);

                if (_isOverwrite && _positionFrames < _frames.Count)
                {
                    _frames[_positionFrames] = frameBytes;
                }
                else if (_positionFrames < _frames.Count)
                {
                    _frames.Insert(_positionFrames, frameBytes);
                }
                else
                {
                    _frames.Add(frameBytes);
                }
                _positionFrames++;
            }

            dto = new VolumeDto
            {
                Volume = volume,
                Length = _frames.Count * FrameSizeMs,
                Position = _positionFrames * FrameSizeMs,
                IsRecording = true,
                IsSpeechmike = false
            };
        }

        _volumeChannel.Writer.TryWrite(dto);
    }

    private static AudioFile BuildOggOpusFile(List<byte[]> frames)
    {
        using var ms = new MemoryStream();
        var decoder = OpusCodecFactory.CreateDecoder(SampleRate, Channels);
        var encoder = OpusCodecFactory.CreateEncoder(SampleRate, Channels, OpusApplication.OPUS_APPLICATION_VOIP);
        var oggOut = new OpusOggWriteStream(encoder, ms);
        var pcmOut = new short[FrameSamples];

        foreach (var frame in frames)
        {
            int decoded = decoder.Decode(frame.AsSpan(), pcmOut.AsSpan(), FrameSamples, false);
            if (decoded > 0)
            {
                oggOut.WriteSamples(pcmOut, 0, decoded);
            }
        }
        oggOut.Finish();

        return new AudioFile
        {
            Length = frames.Count * FrameSizeMs,
            Data = ms.ToArray()
        };
    }

    private static int EstimateOggDurationMs(byte[] oggBytes)
    {
        try
        {
            using var ms = new MemoryStream(oggBytes);
            var decoder = OpusCodecFactory.CreateDecoder(SampleRate, Channels);
            var oggIn = new OpusOggReadStream(decoder, ms);
            int totalSamples = 0;
            while (oggIn.HasNextPacket)
            {
                var pkt = oggIn.DecodeNextPacket();
                if (pkt != null) totalSamples += pkt.Length;
            }
            return totalSamples * 1000 / SampleRate;
        }
        catch
        {
            return 0;
        }
    }

    private string GetSafeAudioPath(string audioName)
    {
        var safe = string.Concat(audioName.Split(Path.GetInvalidFileNameChars()));
        if (string.IsNullOrWhiteSpace(safe)) safe = "audio";
        return Path.Combine(_localStorageDir, safe + ".opus");
    }

    private static Channel<VolumeDto> CreateVolumeChannel() =>
        Channel.CreateBounded<VolumeDto>(new BoundedChannelOptions(64)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = false,
            SingleWriter = true
        });

    public void Dispose()
    {
        StopRecording();
    }
}
