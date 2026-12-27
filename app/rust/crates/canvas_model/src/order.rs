pub const DEFAULT_BYTE: u8 = 0x80;
pub const MAX_ORDER_KEY_BYTES: usize = 1024;

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct OrderKey(Box<[u8]>);

impl Default for OrderKey {
    fn default() -> Self {
        Self(Box::from([DEFAULT_BYTE]))
    }
}

impl OrderKey {
    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }

    pub fn is_default(&self) -> bool {
        self.0.as_ref() == [DEFAULT_BYTE]
    }

    pub fn saved_bytes(&self) -> &[u8] {
        if self.is_default() { &[] } else { &self.0 }
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, String> {
        if bytes.is_empty() {
            return Err("Order key is empty".into());
        }
        if bytes.len() > MAX_ORDER_KEY_BYTES {
            return Err("Order key is too long".into());
        }
        if bytes.last() == Some(&0) {
            return Err("Order key ends with zero".into());
        }
        Ok(Self(Box::from(bytes)))
    }

    pub fn from_saved(bytes: &[u8]) -> Result<Self, String> {
        if bytes.is_empty() {
            return Ok(Self::default());
        }
        Self::from_bytes(bytes)
    }
}

fn finish(mut prefix: Vec<u8>, byte: u8) -> Option<OrderKey> {
    if prefix.len() >= MAX_ORDER_KEY_BYTES {
        return None;
    }
    prefix.push(byte);
    Some(OrderKey(prefix.into_boxed_slice()))
}

pub fn after(a: &OrderKey) -> Option<OrderKey> {
    let ab = a.as_bytes();
    if let Some(i) = ab.iter().position(|&b| b < u8::MAX) {
        return finish(ab[..i].to_vec(), ab[i] + 1);
    }
    finish(ab.to_vec(), DEFAULT_BYTE)
}

pub fn before(b: &OrderKey) -> Option<OrderKey> {
    let bb = b.as_bytes();
    let i = bb.iter().position(|&byte| byte > 0)?;
    if bb[i] > 1 {
        return finish(bb[..i].to_vec(), bb[i] - 1);
    }
    if i + 1 < bb.len() {
        return Some(OrderKey(Box::from(&bb[..=i])));
    }
    let mut out = bb[..i].to_vec();
    out.push(0x00);
    finish(out, DEFAULT_BYTE)
}

pub fn between(a: &OrderKey, b: &OrderKey) -> Option<OrderKey> {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab >= bb {
        return None;
    }
    let shared = ab.len().min(bb.len());
    if let Some(i) = (0..shared).find(|&i| ab[i] != bb[i]) {
        if bb[i] - ab[i] >= 2 {
            let mid = ((u16::from(ab[i]) + u16::from(bb[i])) / 2) as u8;
            return finish(ab[..i].to_vec(), mid);
        }
        if bb.len() > i + 1 {
            return Some(OrderKey(Box::from(&bb[..=i])));
        }
        let mut j = i + 1;
        while j < ab.len() && ab[j] == u8::MAX {
            j += 1;
        }
        if j >= MAX_ORDER_KEY_BYTES {
            return None;
        }
        if j < ab.len() {
            let mid = ((u16::from(ab[j]) + 256) / 2) as u8;
            return finish(ab[..j].to_vec(), mid);
        }
        return finish(ab.to_vec(), DEFAULT_BYTE);
    }
    let j = ab.len() + bb[ab.len()..].iter().position(|&byte| byte > 0)?;
    if bb[j] >= 2 {
        return finish(bb[..j].to_vec(), bb[j] / 2);
    }
    if j + 1 < bb.len() {
        return Some(OrderKey(Box::from(&bb[..=j])));
    }
    let mut out = bb[..j].to_vec();
    out.push(0x00);
    finish(out, DEFAULT_BYTE)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(bytes: &[u8]) -> OrderKey {
        OrderKey::from_bytes(bytes).unwrap()
    }

    fn assert_valid_between(a: &OrderKey, k: &OrderKey, b: &OrderKey) {
        assert!(a < k, "{a:?} < {k:?}");
        assert!(k < b, "{k:?} < {b:?}");
        let raw = k.as_bytes();
        assert!(!raw.is_empty());
        assert!(raw.len() <= MAX_ORDER_KEY_BYTES);
        assert_ne!(*raw.last().unwrap(), 0);
    }

    #[test]
    fn default_key_is_single_0x80_and_serializes_empty() {
        let def = OrderKey::default();
        assert_eq!(def.as_bytes(), &[0x80]);
        assert!(def.is_default());
        assert_eq!(def.saved_bytes(), &[] as &[u8]);
        let raised = key(&[0x81]);
        assert!(!raised.is_default());
        assert_eq!(raised.saved_bytes(), &[0x81]);
    }

    #[test]
    fn after_before_and_between_respect_ordering_and_stay_short() {
        let def = OrderKey::default();
        let next = after(&def).unwrap();
        let prev = before(&def).unwrap();
        assert!(prev < def && def < next);
        assert_eq!(prev.as_bytes(), &[0x7F]);
        assert_eq!(next.as_bytes(), &[0x81]);
        let mid = between(&prev, &next).unwrap();
        assert_valid_between(&prev, &mid, &next);
        assert_eq!(mid, def);
        assert_eq!(after(&key(&[0xFF])).unwrap().as_bytes(), &[0xFF, DEFAULT_BYTE]);
        assert_eq!(before(&key(&[0x01])).unwrap().as_bytes(), &[0x00, DEFAULT_BYTE]);
        assert_eq!(before(&key(&[0x01, 0x80])).unwrap().as_bytes(), &[0x01]);
        assert_eq!(before(&key(&[0x00, 0x02])).unwrap().as_bytes(), &[0x00, 0x01]);
    }

    #[test]
    fn between_always_finds_a_key_after_1000_steps_into_one_gap() {
        let base_a = OrderKey::default();
        let base_b = after(&base_a).unwrap();

        let mut b = base_b.clone();
        for _ in 0..1000 {
            let k = between(&base_a, &b).unwrap();
            assert_valid_between(&base_a, &k, &b);
            b = k;
        }

        let mut a = base_a.clone();
        for _ in 0..1000 {
            let k = between(&a, &base_b).unwrap();
            assert_valid_between(&a, &k, &base_b);
            a = k;
        }

        let mut lo = base_a;
        let mut hi = base_b;
        for step in 0..1000 {
            let k = between(&lo, &hi).unwrap();
            assert_valid_between(&lo, &k, &hi);
            if step % 2 == 0 {
                lo = k;
            } else {
                hi = k;
            }
        }
    }

    #[test]
    fn between_handles_prefix_and_adjacent_byte_edge_cases() {
        let cases = [
            (&[0x80][..], &[0x80, 0x01][..]),
            (&[0x80][..], &[0x80, 0x01, 0x80][..]),
            (&[0x01, 0xFF][..], &[0x02][..]),
        ];
        for (a_bytes, b_bytes) in cases {
            let a = key(a_bytes);
            let b = key(b_bytes);
            let k = between(&a, &b).unwrap();
            assert_valid_between(&a, &k, &b);
        }
        assert_eq!(between(&key(&[0x01, 0xFF]), &key(&[0x02, 0x80])).unwrap().as_bytes(), &[0x02]);
        assert_eq!(between(&key(&[0x80]), &key(&[0x80])), None);
        assert_eq!(between(&key(&[0x81]), &key(&[0x80])), None);
    }

    #[test]
    fn enforces_1024_byte_limit() {
        assert_eq!(after(&key(&[0xFF; MAX_ORDER_KEY_BYTES])), None);
        let mut low = vec![0x00; MAX_ORDER_KEY_BYTES - 1];
        low.push(0x01);
        assert_eq!(before(&key(&low)), None);
        let mut tight_hi = vec![0x80];
        tight_hi.extend(std::iter::repeat_n(0x00, MAX_ORDER_KEY_BYTES - 2));
        tight_hi.push(0x01);
        assert_eq!(between(&key(&[0x80]), &key(&tight_hi)), None);
        let mut tight_lo = vec![0x01];
        tight_lo.extend(std::iter::repeat_n(0xFF, MAX_ORDER_KEY_BYTES - 1));
        assert_eq!(between(&key(&tight_lo), &key(&[0x02, 0x80])).unwrap().as_bytes(), &[0x02]);
    }

    #[test]
    fn rejects_empty_trailing_zero_and_oversized_keys() {
        let too_long = vec![0x80; MAX_ORDER_KEY_BYTES + 1];
        for bad in [&[][..], &[0][..], &[0x80, 0][..], &too_long[..]] {
            assert!(OrderKey::from_bytes(bad).is_err(), "{bad:?}");
        }
        for bad in [&[0][..], &[0x80, 0][..], &too_long[..]] {
            assert!(OrderKey::from_saved(bad).is_err(), "{bad:?}");
        }
        assert_eq!(OrderKey::from_saved(&[]), Ok(OrderKey::default()));
        assert_eq!(OrderKey::from_saved(&[0x80]), Ok(OrderKey::default()));
    }
}
