use std::ffi::c_void;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::ptr::NonNull;
use std::sync::mpsc::{sync_channel, Receiver, SyncSender};
use std::sync::Mutex;
use std::thread::{self, JoinHandle};

const QUEUE: usize = 4;
const BLOCK: usize = 4800;
const FRAME: usize = 960;
const PACKET: usize = 60;
const SECOND: usize = 48000;
const PAGE_BYTES: usize = PACKET * (SECOND / FRAME);
const PAGE_SIZE: u64 = (27 + SECOND / FRAME + PAGE_BYTES) as u64;
const SKIP: usize = 312;
const HEAD: &[u8] = b"OpusHead\x01\x01\x38\x01\x80\xbb\0\0\0\0\0";
const TAGS: &[u8] = b"OpusTags\x08\0\0\0Canvelis\0\0\0\0";

unsafe extern "C" {
    fn take_encoder() -> *mut c_void;
    fn opus_encode(enc: *mut c_void, pcm: *const i16, frame: i32, data: *mut u8, max: i32) -> i32;
    fn opus_encoder_destroy(enc: *mut c_void);
    fn opus_decoder_create(rate: i32, channels: i32, error: *mut i32) -> *mut c_void;
    fn opus_decode(dec: *mut c_void, data: *const u8, len: i32, pcm: *mut i16, frame: i32, fec: i32) -> i32;
    fn opus_decoder_destroy(dec: *mut c_void);
    fn take_checksum(bytes: *mut u8, header: i32, body: i32);
}

fn invalid() -> io::Error { io::ErrorKind::InvalidData.into() }

struct Encoder(NonNull<c_void>);
impl Drop for Encoder {
    fn drop(&mut self) { unsafe { opus_encoder_destroy(self.0.as_ptr()) } }
}

struct Decoder(NonNull<c_void>);
impl Drop for Decoder {
    fn drop(&mut self) { unsafe { opus_decoder_destroy(self.0.as_ptr()) } }
}

fn page(file: &mut File, number: u32, flags: u8, end: u64, data: &[u8]) -> io::Result<()> {
    let packet = if number < 2 { data.len() } else { PACKET };
    let count = data.len() / packet;
    let mut bytes = Vec::with_capacity(27 + count + data.len());
    bytes.extend_from_slice(b"OggS\0");
    bytes.push(flags);
    bytes.extend_from_slice(&end.to_le_bytes());
    bytes.extend_from_slice(b"CNVL");
    bytes.extend_from_slice(&number.to_le_bytes());
    bytes.extend_from_slice(&[0; 4]);
    bytes.push(count as u8);
    bytes.resize(27 + count, packet as u8);
    bytes.extend_from_slice(data);
    unsafe { take_checksum(bytes.as_mut_ptr(), (27 + count) as i32, data.len() as i32) };
    file.write_all(&bytes)?;
    file.sync_all()
}

fn encode(mut file: File, blocks: Receiver<Vec<i16>>, release: SyncSender<Vec<i16>>) -> io::Result<()> {
    let encoder = Encoder(NonNull::new(unsafe { take_encoder() }).ok_or_else(invalid)?);
    page(&mut file, 0, 2, 0, HEAD)?;
    page(&mut file, 1, 0, 0, TAGS)?;
    let mut number = 2;
    let mut end = 0;
    let mut packets = Vec::new();
    let mut frame = [0; FRAME];
    let mut used = 0;
    let mut blocks = blocks.into_iter();
    loop {
        let block = blocks.next();
        let final_block = block.is_none();
        let mut samples = block.unwrap_or_else(|| vec![0; SKIP]);
        end += samples.len() as u64;
        if final_block { samples.resize((used + SKIP).div_ceil(FRAME) * FRAME - used, 0); }
        let mut input = samples.as_slice();
        while !input.is_empty() {
            let n = (FRAME - used).min(input.len());
            frame[used..used + n].copy_from_slice(&input[..n]);
            input = &input[n..];
            used += n;
            if used != FRAME { continue; }
            used = 0;
            let mut packet = [0; PACKET];
            let len = unsafe { opus_encode(encoder.0.as_ptr(), frame.as_ptr(), FRAME as i32, packet.as_mut_ptr(), PACKET as i32) };
            if len != PACKET as i32 { return Err(invalid()); }
            packets.extend_from_slice(&packet);
            if final_block && input.is_empty() { return page(&mut file, number, 4, end, &packets); }
            if packets.len() == PAGE_BYTES {
                page(&mut file, number, 0, u64::from(number - 1) * SECOND as u64, &packets)?;
                number += 1;
                packets.clear();
            }
        }
        let _ = release.try_send(samples);
    }
}

pub struct Writer {
    free: Mutex<Receiver<Vec<i16>>>,
    send: SyncSender<Vec<i16>>,
    worker: JoinHandle<io::Result<()>>,
    samples: u64,
}

impl Writer {
    pub fn create(path: &Path) -> io::Result<Self> {
        Self::from_file(File::create_new(path)?)
    }

    pub(crate) fn from_file(file: File) -> io::Result<Self> {
        let (send, recv) = sync_channel(QUEUE);
        let (release, free) = sync_channel(QUEUE + 2);
        let worker = thread::Builder::new().spawn(move || encode(file, recv, release))?;
        Ok(Self { send, worker, samples: 0, free: free.into() })
    }

    pub fn capture(&mut self, microphone: &mut crate::Microphone) -> io::Result<()> {
        let mut block = [0; BLOCK];
        loop {
            let n = microphone.read(&mut block).map_err(|_| io::Error::other("Microphone stopped"))?;
            if self.worker.is_finished() || self.push(&block[..n]).is_err() {
                microphone.stop();
                return Err(io::ErrorKind::BrokenPipe.into());
            }
            if n < block.len() { return Ok(()); }
        }
    }

    pub fn push(&mut self, samples: &[i16]) -> io::Result<()> {
        for block in samples.chunks(BLOCK) {
            let mut owned = self.free.get_mut().unwrap().try_recv().unwrap_or_else(|_| Vec::with_capacity(BLOCK));
            owned.clear();
            owned.extend_from_slice(block);
            self.send.send(owned).map_err(|_| io::ErrorKind::BrokenPipe)?;
            self.samples += block.len() as u64;
        }
        Ok(())
    }

    pub fn samples(&self) -> u64 { self.samples }

    pub fn finish(self) -> io::Result<()> {
        drop(self.send);
        self.worker.join().map_err(|_| io::Error::other("Audio writer stopped"))?
    }
}

fn read_page(file: &mut File, number: u32) -> io::Result<Option<(Vec<u8>, u64, bool)>> {
    let mut bytes = vec![0; 27];
    let complete = |result: io::Result<()>| match result {
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => Ok(false),
        result => result.map(|_| true),
    };
    if !complete(file.read_exact(&mut bytes))? { return Ok(None); }
    let count = bytes[26] as usize;
    let expected = match number { 0 => HEAD, 1 => TAGS, _ => &[] };
    let packet = if number < 2 { expected.len() } else { PACKET };
    if &bytes[..5] != b"OggS\0" || bytes[18..22] != number.to_le_bytes() ||
        !(1..=50).contains(&count) || (number < 2 && count != 1) { return Err(invalid()); }
    let header = 27 + count;
    bytes.resize(header + packet * count, 0);
    if !complete(file.read_exact(&mut bytes[27..]))? { return Ok(None); }
    let checksum = bytes[22..26].to_vec();
    unsafe { take_checksum(bytes.as_mut_ptr(), header as i32, (packet * count) as i32) };
    if bytes[22..26] != checksum || bytes[27..header].iter().any(|&n| n as usize != packet)
        || (number < 2 && &bytes[header..] != expected) { return Err(invalid()); }
    let end = u64::from_le_bytes(bytes[6..14].try_into().unwrap());
    Ok(Some((bytes.split_off(header), end, bytes[5] == 4)))
}

pub struct Reader {
    file: File,
    start: u64,
    length: u64,
    position: u64,
    decoded: Vec<i16>,
    page: Option<u64>,
    playing: Option<(u64, crate::Playback)>,
}

impl Reader {
    pub fn open(path: &Path) -> io::Result<Self> {
        let mut file = File::open(path)?;
        let mut start = 0;
        let mut length = 0;
        for n in 0.. {
            let (data, end, last) = match read_page(&mut file, n) {
                Ok(Some(page)) => page,
                Ok(None) => break,
                Err(e) if n >= 2 && e.kind() == io::ErrorKind::InvalidData => break,
                Err(e) => return Err(e),
            };
            if n < 2 {
                start = file.stream_position()?;
                continue;
            }
            let limit = u64::from(n - 2) * SECOND as u64 + (data.len() / PACKET * FRAME) as u64;
            if end > limit || limit - end >= FRAME as u64 || (!last && (end != limit || data.len() != PAGE_BYTES)) {
                break;
            }
            let Some(samples) = end.checked_sub(SKIP as u64) else { break };
            length = samples;
            if last { break; }
        }
        Ok(Self { file, start, length, position: 0, decoded: vec![], page: None, playing: None })
    }

    pub fn len_samples(&self) -> u64 { self.length }
    pub fn samples(&self) -> u64 {
        self.playing.as_ref().map_or(self.position, |(start, sink)| start + sink.samples())
    }

    pub fn pause(&mut self) {
        if let Some((start, mut sink)) = self.playing.take() {
            sink.0.stop();
            self.position = start + sink.samples();
        }
    }

    pub fn play(&mut self) -> io::Result<()> {
        if self.playing.is_none() && self.position < self.length {
            let sink = crate::Playback::open().map_err(|_| io::Error::other("Speaker unavailable"))?;
            self.playing = Some((self.position, sink));
        }
        if let Err(error) = self.fill() {
            self.pause();
            return Err(error);
        }
        if self.samples() == self.length { self.pause(); }
        Ok(())
    }

    fn fill(&mut self) -> io::Result<()> {
        let mut block = [0; 4800];
        while self.position < self.length && self.position - self.samples() < 9600 {
            let n = self.decode_into(&mut block)?;
            let (_, sink) = self.playing.as_mut().unwrap();
            let sent = sink.write(&block[..n]).map_err(|_| io::Error::other("Speaker stopped"))?;
            self.position -= (n - sent) as u64;
            if sent < n { break; }
        }
        Ok(())
    }

    pub fn seek(&mut self, position: u64) -> io::Result<()> {
        if position > self.length { return Err(io::ErrorKind::InvalidInput.into()); }
        let resume = self.playing.is_some();
        self.pause();
        self.position = position;
        if resume { self.play()?; }
        Ok(())
    }

    fn decode(&mut self, page: u64) -> io::Result<()> {
        let first = page.saturating_sub(1);
        self.file.seek(SeekFrom::Start(self.start + first * PAGE_SIZE))?;
        let decoder = Decoder(NonNull::new(unsafe { opus_decoder_create(48000, 1, std::ptr::null_mut()) }).ok_or_else(invalid)?);
        self.page = None;
        self.decoded.clear();
        for index in first..=page {
            let (data, _, _) = read_page(&mut self.file, index as u32 + 2)?.ok_or_else(invalid)?;
            for packet in data.as_chunks::<PACKET>().0 {
                let mut frame = [0; FRAME];
                let n = unsafe { opus_decode(decoder.0.as_ptr(), packet.as_ptr(), PACKET as i32, frame.as_mut_ptr(), FRAME as i32, 0) };
                if n != FRAME as i32 { return Err(invalid()); }
                if index == page { self.decoded.extend_from_slice(&frame); }
            }
        }
        self.page = Some(page);
        Ok(())
    }

    pub fn read(&mut self, output: &mut [i16]) -> io::Result<usize> {
        self.pause();
        self.decode_into(output)
    }

    fn decode_into(&mut self, output: &mut [i16]) -> io::Result<usize> {
        let mut written = 0;
        while written < output.len() && self.position < self.length {
            let offset = self.position + SKIP as u64;
            let page = offset / SECOND as u64;
            if self.page != Some(page) { self.decode(page)?; }
            let from = (offset % SECOND as u64) as usize;
            let data = self.decoded.get(from..).filter(|s| !s.is_empty()).ok_or_else(invalid)?;
            let n = (data.len().min(output.len() - written) as u64).min(self.length - self.position) as usize;
            output[written..written + n].copy_from_slice(&data[..n]);
            written += n;
            self.position += n as u64;
        }
        Ok(written)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stalled_encoder_keeps_queued_blocks_owned_until_release() {
        let (send, blocks) = sync_channel(QUEUE);
        let (release, free) = sync_channel(QUEUE + 2);
        let worker = thread::spawn(|| Ok(()));
        let mut writer = Writer { send, worker, samples: 0, free: free.into() };
        for i in 0..QUEUE {
            writer.push(&[i as i16; 480]).unwrap();
        }
        let first = blocks.recv().unwrap();
        assert_eq!(first, [0; 480]);
        writer.push(&[17; 960]).unwrap();
        let address = first.as_ptr();
        release.send(first).unwrap();
        for i in 1..QUEUE {
            assert_eq!(blocks.recv().unwrap(), [i as i16; 480]);
        }
        assert_eq!(blocks.recv().unwrap(), [17; 960]);
        writer.push(&[29; 319]).unwrap();
        let reused = blocks.recv().unwrap();
        assert_eq!(reused.as_ptr(), address);
        assert_eq!(reused, [29; 319]);
        writer.finish().unwrap();
    }
}
