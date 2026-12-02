namespace Arm64MicBroker.Models;

public class RecordingDevice
{
    public int ID { get; set; }
    public string Name { get; set; } = string.Empty;
    public Guid GUID { get; set; }
    public int Channels { get; set; }
}

public class AudioFile
{
    public int Length { get; set; }
    public byte[] Data { get; set; } = Array.Empty<byte>();
}

public class AudioChunk
{
    public int StartPosition { get; set; }
    public int EndPosition { get; set; }
    public List<byte[]> Frames { get; set; } = new();
}

public class VolumeDto
{
    public int Volume { get; set; }
    public int Length { get; set; }
    public int Position { get; set; }
    public bool IsRecording { get; set; }
    public bool IsSpeechmike { get; set; }
}
