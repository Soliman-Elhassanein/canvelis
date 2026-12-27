use super::*;
use std::time::{Duration, Instant};

fn wait_until(mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(2);
    while !ready() {
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn microphone_requires_a_press_and_consent_and_counts_only_captured_samples() {
    let _guard = DEVICE_TEST.lock().unwrap();
    INPUT_OPENS.store(0, Ordering::Relaxed);
    let mut mic = Microphone::default();
    let ask = |mic: &mut Microphone| {
        let Record::Ask(id) = mic.press().unwrap() else { panic!() };
        id
    };
    assert!(!mic.answer(0, true).unwrap());
    let denied = ask(&mut mic);
    assert!(!mic.answer(denied, false).unwrap());
    let cancelled = ask(&mut mic);
    mic.stop();
    let current = ask(&mut mic);
    assert!(!mic.answer(cancelled, true).unwrap());
    assert_eq!(INPUT_OPENS.load(Ordering::Relaxed), 0);
    assert!(mic.answer(current, true).unwrap());
    assert_eq!(INPUT_OPENS.load(Ordering::Relaxed), 1);
    let mut other = Microphone::default();
    let request = ask(&mut other);
    assert_eq!(other.answer(request, true), Err(Error::Busy));
    wait_until(|| mic.samples() >= 960);
    let before = mic.samples();
    let mut block = [1; 960];
    assert_eq!(mic.read(&mut block).unwrap(), 960);
    assert_eq!(block, [0; 960]);
    assert!(mic.samples() >= before);
    mic.stop();
    let end = mic.samples();
    assert!(end >= before);
    assert_eq!(mic.read(&mut block).unwrap() as u64, (end - 960).min(960));
    assert_eq!(mic.samples(), end);
    assert_eq!(mic.press(), Ok(Record::Started));
    assert_eq!(INPUT_OPENS.load(Ordering::Relaxed), 2);
    mic.stop();
}

#[test]
fn playback_counts_consumed_samples_and_excludes_silence() {
    let _guard = DEVICE_TEST.lock().unwrap();
    let mut player = Playback::open().unwrap();
    assert!(matches!(Playback::open(), Err(Error::Busy)));
    assert_eq!(player.samples(), 0);
    let tone = std::array::from_fn::<_, 1920, _>(|i| if i % 100 < 50 { 500 } else { -500 });
    assert_eq!(player.write(&tone).unwrap(), tone.len());
    wait_until(|| player.samples() == 1920);
    std::thread::sleep(Duration::from_millis(30));
    assert_eq!(player.samples(), 1920);
    drop(player);
    assert_eq!(Playback::open().unwrap().samples(), 0);
}
