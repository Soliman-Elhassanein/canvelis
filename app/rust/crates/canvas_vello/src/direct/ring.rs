use super::Refusal;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Owed {
    Nothing,
    Acquire,
    Release,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Free(Owed),
    Rendering,
    Ready(u64),
    Held(u64),
}

#[derive(Debug)]
pub struct Ring {
    states: Vec<State>,
    newest_taken: u64,
}

impl Ring {
    pub fn new(slots: usize) -> Self {
        Self { states: vec![State::Free(Owed::Nothing); slots], newest_taken: 0 }
    }

    pub fn state(&self, slot: usize) -> Option<State> {
        self.states.get(slot).copied()
    }

    pub fn begin(&mut self) -> Option<(usize, Owed)> {
        let pick = self.states.iter().position(|s| *s == State::Free(Owed::Nothing))
            .or_else(|| self.states.iter().position(|s| matches!(s, State::Free(_))))?;
        let State::Free(owed) = self.states[pick] else { unreachable!() };
        self.states[pick] = State::Rendering;
        Some((pick, owed))
    }

    pub fn finish(&mut self, slot: usize, generation: u64, done: Result<(), Owed>) {
        if self.states.get(slot) != Some(&State::Rendering) {
            return;
        }
        self.states[slot] = match done {
            Ok(()) => State::Ready(generation),
            Err(owed) => State::Free(owed),
        };
    }

    pub fn acquire(&mut self, slot: usize, generation: u64) -> Result<(), Refusal> {
        match self.states.get(slot) {
            Some(State::Ready(g)) if *g == generation && generation > self.newest_taken => {
                self.states[slot] = State::Held(generation);
                self.newest_taken = generation;
                Ok(())
            }
            Some(_) => Err(Refusal::Stale),
            None => Err(Refusal::Invalid),
        }
    }

    pub fn release(&mut self, slot: usize, generation: u64) -> Result<(), Refusal> {
        match self.states.get(slot) {
            Some(State::Held(g)) if *g == generation => {
                self.states[slot] = State::Free(Owed::Release);
                Ok(())
            }
            Some(_) => Err(Refusal::Stale),
            None => Err(Refusal::Invalid),
        }
    }

    pub fn discard(&mut self, slot: usize, generation: u64) -> Result<(), Refusal> {
        match self.states.get(slot) {
            Some(State::Ready(g)) if *g == generation => {
                self.states[slot] = State::Free(Owed::Acquire);
                Ok(())
            }
            Some(_) => Err(Refusal::Stale),
            None => Err(Refusal::Invalid),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_signal_is_waited_on_exactly_once() {
        let mut ring = Ring::new(2);
        let (a, owed) = ring.begin().unwrap();
        assert_eq!(owed, Owed::Nothing);
        ring.finish(a, 1, Ok(()));
        ring.acquire(a, 1).unwrap();
        ring.release(a, 1).unwrap();
        let (b, owed) = ring.begin().unwrap();
        assert_ne!(a, b, "an image with nothing owed goes first");
        assert_eq!(owed, Owed::Nothing);
        ring.finish(b, 2, Ok(()));
        ring.discard(b, 2).unwrap();
        let (next, owed) = ring.begin().unwrap();
        assert_eq!((next, owed), (a, Owed::Release));
        let (last, owed) = ring.begin().unwrap();
        assert_eq!((last, owed), (b, Owed::Acquire));
        assert!(ring.begin().is_none(), "two renders hold both images");
    }

    #[test]
    fn late_and_unknown_frames_are_refused() {
        let mut ring = Ring::new(3);
        let (old, _) = ring.begin().unwrap();
        let (new, _) = ring.begin().unwrap();
        ring.finish(new, 5, Ok(()));
        ring.finish(old, 4, Ok(()));
        ring.acquire(new, 5).unwrap();
        assert_eq!(ring.acquire(old, 4), Err(Refusal::Stale), "a frame older than one shown");
        assert_eq!(ring.acquire(new, 5), Err(Refusal::Stale), "taken twice");
        assert_eq!(ring.release(new, 4), Err(Refusal::Stale));
        assert_eq!(ring.acquire(9, 1), Err(Refusal::Invalid));
        ring.discard(old, 4).unwrap();
        assert_eq!(ring.state(old), Some(State::Free(Owed::Acquire)));
    }

    #[test]
    fn a_failed_render_keeps_its_debt() {
        let mut ring = Ring::new(1);
        let (s, _) = ring.begin().unwrap();
        ring.finish(s, 1, Ok(()));
        ring.discard(s, 1).unwrap();
        let (s, owed) = ring.begin().unwrap();
        ring.finish(s, 2, Err(owed));
        assert_eq!(ring.state(s), Some(State::Free(Owed::Acquire)));
        ring.finish(s, 3, Ok(()));
        assert_eq!(ring.state(s), Some(State::Free(Owed::Acquire)), "only a claimed image finishes");
    }
}
