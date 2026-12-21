//! Pauses in the bridge's work steps, so `tests/lock.rs` can hold a frame, tile production,
//! serializing or exporting at the point where it runs and check what waits for it. Built only with
//! the `lock-hooks` feature, which only this crate's own tests enable.

use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::Mutex;
use std::time::Duration;

use canvas_render::{PlacedStroke, TileJob, TileProducer};

/// A held stage gives up waiting after this long, so a test whose edit is stuck behind it fails
/// instead of hanging.
const RELEASE_WAIT: Duration = Duration::from_secs(2);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    /// A frame path call between its read of the session and its planning.
    Read,
    Produce,
    Serialize,
    Export,
}

/// The next time `stage` runs it sends on `entered`, then waits for `release`.
pub struct Hold {
    pub entered: Receiver<()>,
    pub release: Sender<()>,
}

type Armed = Option<(Stage, Sender<()>, Receiver<()>)>;

static ARMED: Mutex<Armed> = Mutex::new(None);

pub fn hold(stage: Stage) -> Hold {
    let (entered_tx, entered) = channel();
    let (release, release_rx) = channel();
    *ARMED.lock().unwrap() = Some((stage, entered_tx, release_rx));
    Hold { entered, release }
}

pub(crate) fn pause(stage: Stage) {
    let armed = {
        let mut armed = ARMED.lock().unwrap();
        if armed.as_ref().is_some_and(|(held, ..)| *held == stage) { armed.take() } else { None }
    };
    if let Some((_, entered, release)) = armed {
        let _ = entered.send(());
        let _ = release.recv_timeout(RELEASE_WAIT);
    }
}

/// The frame path's producer with a pause before each tile it produces.
#[derive(Default)]
pub(crate) struct Paused<P>(P);

impl<P> Paused<P> {
    pub(crate) fn inner(&self) -> &P {
        &self.0
    }
}

impl<P: TileProducer> TileProducer for Paused<P> {
    type Content = P::Content;

    fn produce(&mut self, job: &TileJob<'_>) -> P::Content {
        pause(Stage::Produce);
        self.0.produce(job)
    }

    fn floating(&mut self, strokes: &[PlacedStroke<'_>], pivot: [f64; 2]) -> P::Content {
        self.0.floating(strokes, pivot)
    }

    fn is_blank(&self, content: &P::Content) -> bool {
        self.0.is_blank(content)
    }

    fn rebuilds_for_scale(&self, built: f64, now: f64) -> bool {
        self.0.rebuilds_for_scale(built, now)
    }

    fn clear(&mut self) {
        self.0.clear();
    }
}
