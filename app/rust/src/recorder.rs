use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};
use std::sync::{mpsc, Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use canvas_editor::Recording;
use canvas_audio::{Microphone, Reader, Record, Writer};
use crate::api::{AudioMode, AudioState};

pub enum Command {
    Press(u32),
    Answer(u64, bool, String, Arc<Recording>),
    Play(u32, String, u64),
    Pause,
    PauseRequest(u64),
    Seek(u64),
    SeekRequest(u64, u64),
    StopRequest(u64),
    Stop,
}

type Message = (Command, mpsc::Sender<AudioState>);
static COMMANDS: OnceLock<mpsc::Sender<Message>> = OnceLock::new();
static STATE: Mutex<AudioState> = Mutex::new(AudioState {
    id: 0, mode: AudioMode::Idle, samples: 0, request: 0, error: None,
});

pub fn state() -> AudioState { STATE.lock().unwrap().clone() }

pub fn send(command: Command) -> AudioState {
    let commands = COMMANDS.get_or_init(|| {
        let (sender, receiver) = mpsc::channel();
        std::thread::spawn(move || run(receiver));
        sender
    });
    let (reply, result) = mpsc::channel();
    if commands.send((command, reply)).is_ok() {
        if let Ok(snapshot) = result.recv() { return snapshot; }
    }
    AudioState { error: Some("Audio unavailable".into()), ..AudioState::default() }
}

fn run(receiver: mpsc::Receiver<Message>) {
    let mut worker = Worker::default();
    loop {
        let next = if matches!(worker.status.mode, AudioMode::Recording | AudioMode::Playing) {
            match receiver.recv_timeout(Duration::from_millis(10)) {
                Ok(message) => Some(message),
                Err(mpsc::RecvTimeoutError::Timeout) => None,
                Err(_) => break,
            }
        } else {
            receiver.recv().ok()
        };
        let was_asking = worker.status.mode == AudioMode::Asking;
        let mut reply = None;
        if let Some((command, result)) = next {
            if matches!(worker.status.mode, AudioMode::Recording | AudioMode::Asking)
                && matches!(command, Command::Press(_) | Command::Play(..))
            {
                let _ = result.send(AudioState { error: Some("Another recording is running".into()), ..worker.status.clone() });
                continue;
            }
            worker.command(command);
            reply = Some(result);
        }
        worker.tick();
        if was_asking {
            if let Some((_, _, clock)) = &worker.writer {
                crate::api::start_recording_clock(clock.clone());
            }
        }
        *STATE.lock().unwrap() = worker.status.clone();
        if let Some(result) = reply { let _ = result.send(worker.status.clone()); }
    }
}

#[derive(Default)]
struct Worker {
    status: AudioState,
    mic: Microphone,
    writer: Option<(Writer, PathBuf, Arc<Recording>)>,
    player: Option<Reader>,
    last_progress: Option<Instant>,
}

fn save_error(error: io::Error) -> String {
    if matches!(error.kind(), ErrorKind::StorageFull | ErrorKind::QuotaExceeded) {
        "Disk full".into()
    } else {
        "Couldn’t save the recording".into()
    }
}

impl Worker {
    fn command(&mut self, command: Command) {
        if let Command::Answer(request, ..) = &command {
            if self.status.mode != AudioMode::Asking || self.status.request != *request { return; }
        }
        if let Command::PauseRequest(request) | Command::SeekRequest(request, _) = &command {
            if self.status.request != *request || self.player.is_none() { return; }
        }
        if let Command::StopRequest(request) = &command {
            if self.status.request != *request || self.status.mode == AudioMode::Idle { return; }
        }
        self.status.error = None;
        match command {
            Command::Press(id) => {
                self.stop();
                self.mic = Microphone::default();
                if let Ok(Record::Ask(request)) = self.mic.press() {
                    self.status = AudioState { id, request, mode: AudioMode::Asking, ..AudioState::default() };
                }
            }
            Command::Answer(request, allow, folder, clock) => {
                self.status.mode = AudioMode::Idle;
                match self.mic.answer(request, allow) {
                    Ok(false) => self.status.error = Some("Microphone access declined".into()),
                    Err(_) => self.status.error = Some("No microphone available".into()),
                    Ok(true) => {
                        let path = Path::new(&folder).join(canvas_format::sound_name(clock.key));
                        match std::fs::create_dir_all(folder).and_then(|_| Writer::create(&path)) {
                            Ok(writer) => {
                                self.writer = Some((writer, path, clock));
                                self.status.mode = AudioMode::Recording;
                            }
                            Err(error) => {
                                self.mic.stop();
                                self.status.error = Some(save_error(error));
                            }
                        }
                    }
                }
            }
            Command::Play(id, path, at) => {
                self.stop();
                self.status = AudioState { id, request: canvas_audio::next_audio_request(), ..AudioState::default() };
                match Reader::open(Path::new(&path)) {
                    Ok(mut reader) if reader.len_samples() > 0 => {
                        let _ = reader.seek(at);
                        self.status.mode = AudioMode::Playing;
                        self.player = Some(reader);
                    }
                    Err(e) if e.kind() == ErrorKind::NotFound => self.status.error = Some("Sound file missing".into()),
                    _ => self.status.error = Some("Couldn’t read this recording".into()),
                }
            }
            Command::Pause | Command::PauseRequest(_) => {
                if let Some(player) = &mut self.player {
                    player.pause();
                    self.status.samples = player.samples();
                    self.status.mode = AudioMode::Paused;
                }
            }
            Command::Seek(at) | Command::SeekRequest(_, at) => {
                if let Some(player) = &mut self.player {
                    if player.seek(at.min(player.len_samples())).is_err() {
                        self.stop();
                        self.status.error = Some("Couldn’t seek in this recording".into());
                    } else {
                        self.status.samples = player.samples();
                    }
                }
            }
            Command::Stop | Command::StopRequest(_) => self.stop(),
        }
    }

    fn tick(&mut self) {
        if let Some((writer, _, clock)) = &mut self.writer {
            let failed = writer.capture(&mut self.mic).is_err();
            let samples = self.mic.samples();
            if samples > self.status.samples || self.last_progress.is_none() {
                self.last_progress = Some(Instant::now());
            }
            if failed || self.last_progress.is_some_and(|last| last.elapsed() >= Duration::from_secs(3)) {
                self.status.error = Some("Recording stopped".into());
                self.stop();
            } else {
                self.status.samples = samples;
                clock.update(samples);
            }
        } else if let Some(player) = &mut self.player {
            if self.status.mode != AudioMode::Playing { return; }
            if player.play().is_err() {
                self.stop();
                self.status.error = Some("Couldn’t play this recording".into());
            } else {
                self.status.samples = player.samples();
                if player.samples() >= player.len_samples() { self.stop(); }
            }
        }
    }

    fn stop(&mut self) {
        self.mic.stop();
        self.last_progress = None;
        if let Some((mut writer, path, clock)) = self.writer.take() {
            let drained = writer.capture(&mut self.mic);
            self.status.samples = writer.samples();
            clock.stop(self.status.samples);
            if let Err(error) = writer.finish().and(drained) {
                self.status.error = Some(save_error(error));
                self.status.samples = Reader::open(&path).map_or(0, |reader| reader.len_samples());
                clock.stop(self.status.samples);
            }
        }
        self.player = None;
        self.status.mode = AudioMode::Idle;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::*;
    static DEVICE: Mutex<()> = Mutex::new(());

    #[test]
    fn late_playback_commands_cannot_change_a_reopened_take() {
        let (_, name) = new_sound_name();
        let path = std::env::temp_dir().join(name);
        let mut writer = Writer::create(&path).unwrap();
        writer.push(&[500; 4800]).unwrap();
        writer.finish().unwrap();
        let mut worker = Worker::default();
        let play = || Command::Play(1, path.to_string_lossy().into_owned(), 0);
        worker.command(play());
        let first = worker.status.request;
        worker.command(play());
        let second = worker.status.request;
        assert_ne!(first, second);
        worker.command(Command::PauseRequest(first));
        worker.command(Command::SeekRequest(first, 2400));
        assert_eq!(worker.status.mode, AudioMode::Playing);
        assert_eq!(worker.player.as_ref().unwrap().samples(), 0);
        worker.command(Command::PauseRequest(second));
        assert_eq!(worker.status.mode, AudioMode::Paused);
        worker.command(Command::SeekRequest(second, 1200));
        assert_eq!(worker.status.samples, 1200);
        worker.command(Command::StopRequest(second));
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn stale_stop_preserves_denial_and_the_next_request() {
        let mut worker = Worker::default();
        worker.command(Command::Press(1));
        let first = worker.status.request;
        worker.command(Command::Answer(first, false, String::new(), Arc::new(Recording::new(1))));
        worker.command(Command::StopRequest(first));
        assert_eq!(worker.status.error.as_deref(), Some("Microphone access declined"));
        worker.command(Command::Press(1));
        let second = worker.status.request;
        assert_ne!(first, second);
        worker.command(Command::StopRequest(first));
        assert_eq!(worker.status.mode, AudioMode::Asking);
        assert_eq!(worker.status.request, second);
        worker.command(Command::StopRequest(second));
        assert_eq!(worker.status.mode, AudioMode::Idle);
    }

    #[test]
    #[cfg(feature = "silent-audio")]
    fn a_late_grant_preserves_the_newer_denial() {
        let _guard = DEVICE.lock().unwrap();
        let cancelled = press_record(1);
        stop_audio();
        let current = press_record(2);
        assert_ne!(current.request, cancelled.request);
        let (key, name) = new_sound_name();
        let folder = std::env::temp_dir();
        let answer = |request, allow| answer_record(request, allow, folder.to_string_lossy().into_owned(), key);
        let denied = answer(current.request, false);
        assert_eq!(denied.error.as_deref(), Some("Microphone access declined"));
        let late = answer(cancelled.request, true);
        let state = audio_state();
        stop_audio();
        assert!(!folder.join(name).exists());
        for snapshot in [late, state] {
            assert_eq!(snapshot.mode, AudioMode::Idle);
            assert_eq!(snapshot.id, 2);
            assert_eq!(snapshot.request, current.request);
            assert_eq!(snapshot.error, denied.error);
        }
    }

    #[test]
    #[cfg_attr(not(feature = "silent-audio"), ignore = "requires silent-audio")]
    fn stalled_input_finishes_the_take_with_the_queued_samples() {
        let _guard = DEVICE.lock().unwrap();
        assert!(silent_audio());
        let (key, name) = new_sound_name();
        let folder = std::env::temp_dir();
        let path = folder.join(name);
        let mut worker = Worker::default();
        worker.command(Command::Press(1));
        worker.command(Command::Answer(worker.status.request, true, folder.to_string_lossy().into_owned(), Arc::new(Recording::new(key))));
        assert_eq!(worker.status.mode, AudioMode::Recording);
        let deadline = Instant::now() + Duration::from_secs(2);
        while worker.mic.samples() < 960 {
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(5));
        }
        worker.mic.stop();
        let samples = worker.mic.samples();
        worker.last_progress = Some(Instant::now() - Duration::from_secs(3));
        worker.tick();
        assert_eq!(worker.status.mode, AudioMode::Recording);
        worker.last_progress = Some(Instant::now() - Duration::from_secs(3));
        worker.tick();
        assert_eq!(worker.status.mode, AudioMode::Idle);
        assert_eq!(worker.status.samples, samples);
        assert_eq!(Reader::open(&path).unwrap().len_samples(), samples);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    #[cfg_attr(not(feature = "silent-audio"), ignore = "requires silent-audio")]
    fn worker_gates_capture_and_tracks_the_take() {
        let _guard = DEVICE.lock().unwrap();
        assert!(silent_audio());
        let (key, name) = new_sound_name();
        let folder = std::env::temp_dir();
        let path = folder.join(name);
        let answer = |request, allow| answer_record(request, allow, folder.to_string_lossy().into_owned(), key);
        let cancelled = press_record(1);
        assert_eq!(cancelled.mode, AudioMode::Asking);
        assert!(!path.exists());
        stop_audio();
        let current = press_record(1);
        assert_eq!(answer(cancelled.request, true).mode, AudioMode::Asking);
        assert_eq!(answer(current.request, false).mode, AudioMode::Idle);
        assert!(!path.exists());
        new_canvas();
        frame(800., 600., 16667, None, None);
        let id = add_recorder().unwrap();
        let ask = press_record(id);
        assert_eq!(answer(ask.request, true).mode, AudioMode::Recording);
        assert_eq!(stop_audio_request(cancelled.request).mode, AudioMode::Recording);
        assert!(press_record(2).error.is_some());
        let wait = |n| {
            let until = Instant::now() + Duration::from_secs(3);
            while audio_state().samples < n {
                assert!(Instant::now() < until);
                std::thread::sleep(Duration::from_millis(10));
            }
        };
        assert!(set_recorder_sound(id, key, 0));
        wait(4800);
        assert_eq!(answer(ask.request, true).mode, AudioMode::Recording);
        let down = audio_state().samples;
        pointer_down(1, 20., 20., None, 1);
        wait(down + 4800);
        pointer_move(1, 140., 45., None, 2);
        pointer_up(1, 3);
        let up = audio_state().samples;
        pointer_down(2, 40., 40., None, 4);
        wait(up + 4800);
        let end = stop_audio_request(ask.request);
        pointer_up(2, 5);
        assert!(finish_sound(key, end.samples));
        let saved = save_document(vec![1; 16]).unwrap();
        let doc = canvas_format::parse(&saved).unwrap();
        let times: Vec<_> = doc.tiles.iter().flat_map(|t| t.strokes.iter().map(|s| s.time.unwrap())).collect();
        assert_eq!(times.len(), 2);
        assert_eq!(times[0].key, key);
        assert!(times[0].start >= down && times[0].end >= down + 4800);
        assert!(times[0].end <= up + 960);
        assert_eq!(times[1].end, end.samples);
        assert_eq!(end.mode, AudioMode::Idle);
        assert_eq!(end.samples, Reader::open(&path).unwrap().len_samples());
        let export = || export_geometry(&export_snapshot(800., 600.), canvas_export::ExportRange::Screen, None, None, canvas_export::ExportUnit::Px);
        let rest = export();
        assert!(!rest.pages[0].strokes.is_empty());
        assert_eq!(play_audio(1, path.to_string_lossy().into_owned(), 0).mode, AudioMode::Playing);
        let playback = audio_state().request;
        assert_ne!(playback, ask.request);
        assert_eq!(stop_audio_request(ask.request).mode, AudioMode::Playing);
        wait(960);
        let replayed = frame(800., 600., 16667, None, Some((id, key)));
        assert!(replayed.tiles.is_empty());
        assert!(!replayed.replay.unwrap().is_empty());
        assert_eq!(save_document(vec![1; 16]).unwrap(), saved);
        assert_eq!(export().pages, rest.pages);
        assert!(!frame(800., 600., 16667, None, None).tiles.is_empty());
        assert_eq!(audio_state().mode, AudioMode::Playing);
        pointer_down(3, 70., 60., None, 6);
        pointer_up(3, 7);
        let doc = canvas_format::parse(&save_document(vec![1; 16]).unwrap()).unwrap();
        assert_eq!(doc.tiles.last().unwrap().strokes.last().unwrap().time, None);
        assert_eq!(pause_audio().mode, AudioMode::Paused);
        assert_eq!(seek_audio(3000).samples, 3000);
        stop_audio();
        std::fs::remove_file(path).unwrap();
    }
}
