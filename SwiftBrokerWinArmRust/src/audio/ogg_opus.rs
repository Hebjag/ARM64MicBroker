use std::sync::OnceLock;

pub const SAMPLE_RATE: u32 = 48_000;
pub const FRAME_SAMPLES: usize = 960; // 20 ms at 48 kHz
pub const DEFAULT_PRE_SKIP: u16 = 312;

fn crc_table() -> &'static [u32; 256] {
    static TABLE: OnceLock<[u32; 256]> = OnceLock::new();
    TABLE.get_or_init(|| {
        let mut table = [0u32; 256];
        for i in 0..256 {
            let mut r = (i as u32) << 24;
            for _ in 0..8 {
                if (r & 0x8000_0000) != 0 {
                    r = (r << 1) ^ 0x04C1_1DB7;
                } else {
                    r <<= 1;
                }
            }
            table[i] = r;
        }
        table
    })
}

pub fn ogg_crc32(data: &[u8]) -> u32 {
    let table = crc_table();
    let mut crc = 0u32;
    for &byte in data {
        let idx = ((crc >> 24) ^ (byte as u32)) as usize;
        crc = (crc << 8) ^ table[idx];
    }
    crc
}

pub fn mux(frames: &[Vec<u8>], pre_skip: u16) -> Vec<u8> {
    let mut output = Vec::new();
    let serial: u32 = uuid::Uuid::new_v4().as_u128() as u32 | 1;
    let mut page_seq: u32 = 0;

    // Page 0: OpusHead (BOS)
    let mut head = Vec::with_capacity(19);
    head.extend_from_slice(b"OpusHead");
    head.push(1); // version
    head.push(1); // channel count (mono)
    head.extend_from_slice(&pre_skip.to_le_bytes());
    head.extend_from_slice(&SAMPLE_RATE.to_le_bytes());
    head.extend_from_slice(&0i16.to_le_bytes()); // output gain
    head.push(0); // channel mapping family
    output.extend_from_slice(&make_page(&[&head], 0x02, 0, serial, page_seq));
    page_seq += 1;

    // Page 1: OpusTags
    let vendor = b"SwiftBrokerWinArmRust";
    let mut tags = Vec::with_capacity(16 + vendor.len());
    tags.extend_from_slice(b"OpusTags");
    tags.extend_from_slice(&(vendor.len() as u32).to_le_bytes());
    tags.extend_from_slice(vendor);
    tags.extend_from_slice(&0u32.to_le_bytes()); // user comment list length
    let tags_flags = if frames.is_empty() { 0x04 } else { 0x00 };
    output.extend_from_slice(&make_page(&[&tags], tags_flags, 0, serial, page_seq));
    page_seq += 1;

    if frames.is_empty() {
        return output;
    }

    // Audio pages: batch up to 50 packets per page (1 s), respecting max 255 Ogg segments per page
    let mut idx = 0usize;
    let mut granule: i64 = pre_skip as i64;
    while idx < frames.len() {
        let mut batch: Vec<&[u8]> = Vec::new();
        let mut segment_count = 0usize;
        while idx < frames.len() && batch.len() < 50 {
            let pkt = frames[idx].as_slice();
            let needed_segments = (pkt.len() / 255) + 1;
            if segment_count + needed_segments > 255 && !batch.is_empty() {
                break;
            }
            batch.push(pkt);
            segment_count += needed_segments;
            granule += FRAME_SAMPLES as i64;
            idx += 1;
        }
        let flags = if idx >= frames.len() { 0x04 } else { 0x00 };
        output.extend_from_slice(&make_page(&batch, flags, granule, serial, page_seq));
        page_seq += 1;
    }

    output
}

#[derive(Debug, Clone)]
pub struct DemuxedStream {
    #[allow(dead_code)]
    pub channels: usize,
    pub pre_skip: usize,
    pub packets: Vec<Vec<u8>>,
    pub last_granule_position: i64,
}

pub fn demux(data: &[u8]) -> Option<DemuxedStream> {
    let mut offset = 0usize;
    let mut all_packets: Vec<Vec<u8>> = Vec::new();
    let mut current_packet: Vec<u8> = Vec::new();
    let mut last_granule: i64 = 0;

    while offset + 27 <= data.len() {
        if &data[offset..offset + 4] != b"OggS" {
            return None;
        }
        let mut gran_bytes = [0u8; 8];
        gran_bytes.copy_from_slice(&data[offset + 6..offset + 14]);
        let granule = i64::from_le_bytes(gran_bytes);
        if granule >= 0 {
            last_granule = granule;
        }
        let num_segments = data[offset + 26] as usize;
        let seg_start = offset + 27;
        let payload_start = seg_start + num_segments;
        if payload_start > data.len() {
            break;
        }

        let payload_len: usize = data[seg_start..payload_start].iter().map(|&b| b as usize).sum();
        if payload_start + payload_len > data.len() {
            break;
        }

        let mut cursor = payload_start;
        for s in 0..num_segments {
            let seg_len = data[seg_start + s] as usize;
            if seg_len > 0 {
                current_packet.extend_from_slice(&data[cursor..cursor + seg_len]);
                cursor += seg_len;
            }
            if seg_len < 255 {
                all_packets.push(std::mem::take(&mut current_packet));
            }
        }

        offset = payload_start + payload_len;
    }

    if all_packets.len() < 2 {
        return None;
    }
    let head = &all_packets[0];
    if head.len() < 19 || &head[..8] != b"OpusHead" {
        return None;
    }

    let channels = (head[9] as usize).max(1);
    let pre_skip = u16::from_le_bytes([head[10], head[11]]) as usize;
    let packets = all_packets.into_iter().skip(2).collect();

    Some(DemuxedStream {
        channels,
        pre_skip,
        packets,
        last_granule_position: last_granule,
    })
}

pub fn estimate_duration_ms(data: &[u8]) -> i32 {
    let stream = match demux(data) {
        Some(s) => s,
        None => return 0,
    };
    if stream.last_granule_position > stream.pre_skip as i64 {
        let samples = stream.last_granule_position - stream.pre_skip as i64;
        return ((samples * 1000) / SAMPLE_RATE as i64) as i32;
    }
    let total_samples: usize = stream.packets.iter().map(|p| packet_sample_count(p)).sum();
    ((total_samples as i64 * 1000) / SAMPLE_RATE as i64) as i32
}

pub fn packet_sample_count(packet: &[u8]) -> usize {
    let toc = match packet.first() {
        Some(&b) => b,
        None => return 0,
    };
    let config = (toc >> 3) as usize;
    let frame_samples = if config < 12 {
        [480, 960, 1920, 2880][config & 0x03]
    } else if config < 16 {
        if (config & 0x01) == 0 {
            480
        } else {
            960
        }
    } else {
        [120, 240, 480, 960][config & 0x03]
    };

    let count = match toc & 0x03 {
        0 => 1,
        1 | 2 => 2,
        3 => packet.get(1).map(|&b| (b & 0x3F) as usize).unwrap_or(1),
        _ => 1,
    };
    frame_samples * count
}

fn make_page(
    packets: &[&[u8]],
    header_type: u8,
    granule_position: i64,
    serial: u32,
    page_sequence: u32,
) -> Vec<u8> {
    let mut lacing = Vec::new();
    let mut payload_len = 0usize;
    for pkt in packets {
        let mut remaining = pkt.len();
        while remaining >= 255 {
            lacing.push(255u8);
            remaining -= 255;
        }
        lacing.push(remaining as u8);
        payload_len += pkt.len();
    }

    let mut page = Vec::with_capacity(27 + lacing.len() + payload_len);
    page.extend_from_slice(b"OggS");
    page.push(0); // stream structure version
    page.push(header_type);
    page.extend_from_slice(&granule_position.to_le_bytes());
    page.extend_from_slice(&serial.to_le_bytes());
    page.extend_from_slice(&page_sequence.to_le_bytes());
    page.extend_from_slice(&0u32.to_le_bytes()); // CRC placeholder at 22..26
    page.push(lacing.len() as u8);
    page.extend_from_slice(&lacing);
    for pkt in packets {
        page.extend_from_slice(pkt);
    }

    let crc = ogg_crc32(&page);
    page[22..26].copy_from_slice(&crc.to_le_bytes());
    page
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mux_and_demux_roundtrip() {
        let frames = vec![vec![0xFC, 0x01, 0x02], vec![0xFC, 0x03, 0x04, 0x05]];
        let ogg = mux(&frames, DEFAULT_PRE_SKIP);
        assert_eq!(&ogg[..4], b"OggS");
        let stream = demux(&ogg).expect("valid ogg stream");
        assert_eq!(stream.channels, 1);
        assert_eq!(stream.pre_skip, DEFAULT_PRE_SKIP as usize);
        assert_eq!(stream.packets, frames);
        assert_eq!(estimate_duration_ms(&ogg), 40);
    }
}
