use super::*;
use std::fs;

#[test]
fn seek_and_recover_complete_pages() {
    let path = std::env::temp_dir().join(format!("take-{}.opus", std::process::id()));
    let pcm: Vec<i16> = (0..144_777).map(|i| if i % 100 < 50 { 2000 } else { -2000 }).collect();
    let mut writer = Writer::create(&path).unwrap();
    for chunk in pcm.chunks(733) { writer.push(chunk).unwrap(); }
    assert_eq!(writer.samples(), pcm.len() as u64);
    writer.finish().unwrap();
    let bytes = fs::read(&path).unwrap();
    let mut reader = Reader::open(&path).unwrap();
    assert_eq!(reader.len_samples(), pcm.len() as u64);
    reader.seek(101_123).unwrap();
    let mut out = [0; 960];
    assert_eq!(reader.read(&mut out).unwrap(), 960);
    assert!(out.iter().any(|x| x.abs() > 100));
    assert_eq!(reader.samples(), 102_083);
    reader.seek(144_770).unwrap();
    assert_eq!(reader.read(&mut out).unwrap(), 7);
    assert_eq!(reader.read(&mut out).unwrap(), 0);
    drop(reader);
    let starts: Vec<_> = bytes.windows(4).enumerate().filter_map(|(i,b)| (b == b"OggS").then_some(i)).collect();
    assert_eq!(starts.len(), 6);
    for cut in (0..bytes.len()).step_by(53).chain(starts.iter().copied()) {
        fs::write(&path, &bytes[..cut]).unwrap();
        let mut recovered = Reader::open(&path).unwrap();
        let pages = starts[3..].iter().filter(|&&i| i <= cut).count();
        let expected = (pages * 48000).saturating_sub(312) as u64;
        assert_eq!(recovered.len_samples(), expected, "cut {cut}");
        if expected > 0 {
            recovered.seek(expected - 1).unwrap();
            assert_eq!(recovered.read(&mut out).unwrap(), 1);
        }
    }
    fs::remove_file(path).unwrap();
}

#[cfg(target_os = "linux")]
#[test]
fn full_disk_stops_writer() {
    let file = fs::File::options().write(true).open("/dev/full").unwrap();
    let mut writer = Writer::from_file(file).unwrap();
    let _ = writer.push(&[0; 960]);
    assert_eq!(writer.finish().unwrap_err().kind(), std::io::ErrorKind::StorageFull);
}

#[test]
fn clocks_resume_and_seek_with_silent_devices() {
    let _guard = DEVICE_TEST.lock().unwrap();
    let path = std::env::temp_dir().join(format!("clock-{}.opus", std::process::id()));
    let mut writer = Writer::create(&path).unwrap();
    let mut mic = Microphone::default();
    let Record::Ask(id) = mic.press().unwrap() else { panic!() };
    mic.answer(id, true).unwrap();
    let wait = || std::thread::sleep(std::time::Duration::from_millis(80));
    wait();
    writer.capture(&mut mic).unwrap();
    mic.stop();
    writer.capture(&mut mic).unwrap();
    let first = writer.samples();
    assert!(first > 0);
    mic.press().unwrap();
    wait();
    mic.stop();
    writer.capture(&mut mic).unwrap();
    assert!(writer.samples() > first);
    writer.push(&[400; 48000]).unwrap();
    writer.finish().unwrap();
    let mut player = Reader::open(&path).unwrap();
    player.play().unwrap();
    wait();
    player.pause();
    let paused = player.samples();
    assert!(paused > 0);
    wait();
    assert_eq!(player.samples(), paused);
    player.play().unwrap();
    wait();
    assert!(player.samples() > paused);
    player.seek(24000).unwrap();
    wait();
    player.pause();
    assert!(player.samples() > 24000);
    player.seek(12000).unwrap();
    assert_eq!(player.samples(), 12000);
    fs::remove_file(path).unwrap();
}

#[test]
fn interrupted_take_reopens_with_the_original_tones_in_order() {
    let path = std::env::temp_dir().join(format!("ordered-{}.opus", std::process::id()));
    let tone = |period: usize| -> Vec<i16> {
        (0..48_000).map(|i| if i % period < period / 2 { 8000 } else { -8000 }).collect()
    };
    let first = tone(96);
    let second = tone(48);
    let mut writer = Writer::create(&path).unwrap();
    writer.push(&first).unwrap();
    writer.push(&second).unwrap();
    writer.push(&first[..733]).unwrap();
    writer.finish().unwrap();
    let mut bytes = fs::read(&path).unwrap();
    bytes.pop().unwrap();
    fs::write(&path, bytes).unwrap();
    let mut reader = Reader::open(&path).unwrap();
    assert_eq!(reader.len_samples(), 96_000 - 312);
    let mut decoded = vec![0; 96_000];
    let n = reader.read(&mut decoded).unwrap();
    assert_eq!(n, 96_000 - 312);
    assert_eq!(reader.read(&mut [0; 1]).unwrap(), 0);
    drop(reader);
    let mut reopened = Reader::open(&path).unwrap();
    let mut block = [0; 4800];
    for (at, sign) in [(72_000, 1), (24_000, -1)] {
        reopened.seek(at as u64).unwrap();
        assert_eq!(reopened.read(&mut block).unwrap(), block.len());
        assert_eq!(&block[..], &decoded[at..at + block.len()]);
        let correlation = block.iter().zip(&block[48..])
            .map(|(&x, &y)| i64::from(x) * i64::from(y)).sum::<i64>();
        assert_eq!(correlation.signum(), sign, "sample {at}");
    }
    drop(reopened);
    fs::remove_file(path).unwrap();
}

#[test]
fn damaged_pages_end_playback_at_the_last_verified_page() {
    let path = std::env::temp_dir().join(format!("damaged-{}.opus", std::process::id()));
    let mut writer = Writer::create(&path).unwrap();
    writer.push(&vec![500; 180000]).unwrap();
    writer.finish().unwrap();
    let bytes = fs::read(&path).unwrap();
    let starts: Vec<_> = bytes.windows(4).enumerate().filter_map(|(i,b)| (b == b"OggS").then_some(i)).collect();
    for (page, offset) in [(5, 0), (5, 123), (3, 234), (2, 0), (1, 0), (0, 0)] {
        let mut broken = bytes.clone();
        let at = starts[page] + offset;
        match offset {
            0 => broken[at..].fill(0),
            123 => broken[at..at + 6].copy_from_slice(&[49, 218, 55, 99, 17, 123]),
            _ => broken[at] ^= 1,
        }
        fs::write(&path, broken).unwrap();
        if page < 2 {
            assert!(Reader::open(&path).is_err());
            continue;
        }
        let mut reader = Reader::open(&path).unwrap();
        let expected = ((page - 2) * 48000).saturating_sub(312);
        assert_eq!(reader.len_samples(), expected as u64);
        assert_eq!(reader.read(&mut vec![0; 180000]).unwrap(), expected);
    }
    fs::remove_file(path).unwrap();
}

#[test]
fn irregular_writes_preserve_packets_and_decoded_samples_across_seeks() {
    let pcm: Vec<_> = (0..147_231).map(|i| ((i * 137) % 30_001 - 15_000) as i16).collect();
    let record = |chunk| {
        let path = std::env::temp_dir().join(format!("blocks-{}-{chunk}.opus", std::process::id()));
        let mut writer = Writer::create(&path).unwrap();
        for block in pcm.chunks(chunk) { writer.push(block).unwrap(); }
        assert_eq!(writer.samples(), pcm.len() as u64);
        writer.finish().unwrap();
        path
    };
    let reference = record(pcm.len());
    let path = record(517);
    assert_eq!(fs::read(&path).unwrap(), fs::read(&reference).unwrap());
    let mut decoded = vec![0; pcm.len()];
    assert_eq!(Reader::open(&reference).unwrap().read(&mut decoded).unwrap(), pcm.len());
    assert!(decoded.iter().any(|&v| v != 0));
    let mut reader = Reader::open(&path).unwrap();
    assert_eq!(reader.len_samples(), pcm.len() as u64);
    let mut out = [0; 4800];
    for at in [0, 47687, 143687, 95688, 1, 147230, 147231, 0] {
        reader.seek(at as u64).unwrap();
        let n = reader.read(&mut out).unwrap();
        assert_eq!(n, (pcm.len() - at).min(out.len()));
        assert_eq!(&out[..n], &decoded[at..at + n]);
    }
    drop(reader);
    fs::remove_file(path).unwrap();
    fs::remove_file(reference).unwrap();
}

#[test]
fn capture_drains_the_ring_after_storage_backpressure() {
    let _guard = DEVICE_TEST.lock().unwrap();
    let path = std::env::temp_dir().join(format!("drain-{}.opus", std::process::id()));
    let mut writer = Writer::create(&path).unwrap();
    let mut mic = Microphone::default();
    let Record::Ask(id) = mic.press().unwrap() else { panic!() };
    assert!(mic.answer(id, true).unwrap());
    let mut peak = 0;
    let mut longest = 0;
    let start = std::time::Instant::now();
    while writer.samples() < 72_000 {
        assert!(start.elapsed() < std::time::Duration::from_secs(10));
        std::thread::sleep(std::time::Duration::from_millis(10));
        peak = peak.max(mic.samples() - writer.samples());
        let started = std::time::Instant::now();
        writer.capture(&mut mic).unwrap();
        longest = longest.max(started.elapsed().as_nanos());
        peak = peak.max(mic.samples() - writer.samples());
    }
    mic.stop();
    let samples = mic.samples();
    writer.capture(&mut mic).unwrap();
    assert_eq!(writer.samples(), samples);
    writer.finish().unwrap();
    assert_eq!(Reader::open(&path).unwrap().len_samples(), samples);
    eprintln!("mic_ring_observed_peak_samples={peak} longest_drain_ns={longest} captured_samples={samples}");
    fs::remove_file(path).unwrap();
}
