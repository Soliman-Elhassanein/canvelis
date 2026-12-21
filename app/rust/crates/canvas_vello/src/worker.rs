use std::cell::Cell;
use std::sync::mpsc::{self, SyncSender};
use std::sync::OnceLock;

const QUEUE_CAPACITY: usize = 64;

type Job = Box<dyn FnOnce() + Send + 'static>;

thread_local! {
    static CURRENT_WORKER: Cell<Option<&'static str>> = const { Cell::new(None) };
}

pub(crate) struct Worker {
    tx: OnceLock<Option<SyncSender<Job>>>,
    name: &'static str,
}

impl Worker {
    pub(crate) const fn new(name: &'static str) -> Self {
        Self { tx: OnceLock::new(), name }
    }

    fn sender(&self) -> Option<&SyncSender<Job>> {
        self.tx
            .get_or_init(|| {
                let (tx, rx) = mpsc::sync_channel::<Job>(QUEUE_CAPACITY);
                let name = self.name;
                match std::thread::Builder::new().name(name.into()).spawn(move || {
                    CURRENT_WORKER.with(|slot| slot.set(Some(name)));
                    while let Ok(job) = rx.recv() {
                        job();
                    }
                }) {
                    Ok(_) => Some(tx),
                    Err(_) => None,
                }
            })
            .as_ref()
    }

    pub(crate) fn run<R: Send + 'static>(&self, f: impl FnOnce() -> R + Send + 'static) -> R {
        if CURRENT_WORKER.with(|slot| slot.get()) == Some(self.name) {
            return f();
        }
        let Some(tx) = self.sender() else {
            return f();
        };
        let (done_tx, done_rx) = mpsc::sync_channel(1);
        let job: Job = Box::new(move || {
            let _ = done_tx.send(std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)));
        });
        if let Err(err) = tx.send(job) {
            (err.0)();
        }
        match done_rx.recv() {
            Ok(Ok(value)) => value,
            Ok(Err(payload)) => std::panic::resume_unwind(payload),
            Err(_) => panic!("vello worker channel closed"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reentrant_run_does_not_deadlock_and_worker_survives_panic() {
        static TEST_WORKER: Worker = Worker::new("canvelis-test-worker");
        let nested = TEST_WORKER.run(|| TEST_WORKER.run(|| 42));
        assert_eq!(nested, 42);

        let panicked = std::panic::catch_unwind(|| {
            TEST_WORKER.run(|| -> i32 { panic!("boom") })
        });
        assert!(panicked.is_err());

        let after = TEST_WORKER.run(|| 99);
        assert_eq!(after, 99);
    }
}
