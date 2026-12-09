//! Update checks: is a release list really signed by the developers, and is a download the file the
//! list describes? Everything else about updates lives in Dart.

use std::fs::File;
use std::io::Read;

use minisign_verify::{PublicKey, Signature};
use sha2::{Digest, Sha256};

/// The developers' release-signing public key (minisign). Only its private half can sign a release
/// list the app will trust.
pub const RELEASE_PUBLIC_KEY: &str = "RWQHzkZ/r8T8RXTsNv7AGRnRSIzK9pmax3c67nlzoQ7SEijVnm5pFydj";

/// True when `signature` (the full text of a `.minisig` file) is a valid signature of exactly `data`
/// by the release key.
pub fn verify_signature(data: &[u8], signature: &str) -> bool {
    verify_signature_with_key(RELEASE_PUBLIC_KEY, data, signature)
}

/// As [`verify_signature`] with another public key. Callers outside tests reach it only in test
/// builds of the core (see `api::update_verify_signature_with_key`).
pub fn verify_signature_with_key(public_key: &str, data: &[u8], signature: &str) -> bool {
    let (Ok(key), Ok(sig)) = (PublicKey::from_base64(public_key), Signature::decode(signature)) else {
        return false;
    };
    key.verify(data, &sig, false).is_ok()
}

/// True when the file at `path` is exactly `size` bytes long and its SHA-256 is `sha256` (64 hex
/// digits). Reads the file in pieces, never all at once.
pub fn verify_file(path: &str, size: u64, sha256: &str) -> bool {
    let Ok(mut file) = File::open(path) else { return false };
    if file.metadata().map(|m| m.len()).ok() != Some(size) {
        return false;
    }
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 1 << 16];
    let mut read_total = 0u64;
    loop {
        match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => {
                hasher.update(&buffer[..n]);
                read_total += n as u64;
            }
            Err(_) => return false,
        }
    }
    let digest: String = hasher.finalize().iter().map(|b| format!("{b:02x}")).collect();
    read_total == size && digest == sha256
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    const TEST_KEY: &str = "RWTxgfJdPIuIrruv9JK2k559fH/uQRR4lD28jIf2oRoqI7+P+JMzE7Ib";
    const OTHER_KEY: &str = "RWQIgzfKu8zh7xVyC8Z86UwxR7SxJ2rPGUydy8PtXchAagJVZzMJn4Ey";
    const DATA: &[u8] = br#"{"schema":1,"version":"0.3.0"}"#;
    const SIGNATURE: &str = "untrusted comment: signature from minisign secret key
RUTxgfJdPIuIrj8xrj2bCJ+RaW+cwBNsBCR33bvAc0j3EqFCV7PRtt93pcKEZFJ8QJxi3VsHLtm0/qcPLVuMDzbZ696dSzDW0AI=
trusted comment: canvelis 0.3.0
+AFQ7sRD/irfd34bQd4t1qu3U9fu3lhIecemuWGFuPvX1nh3+E2FDffzZ/YlzmhopyyYZFreJhHzRMBiAjW0Dg==
";

    #[test]
    fn a_good_signature_verifies() {
        assert!(verify_signature_with_key(TEST_KEY, DATA, SIGNATURE));
    }

    #[test]
    fn a_changed_byte_in_the_data_is_refused() {
        let mut data = DATA.to_vec();
        data[20] ^= 1;
        assert!(!verify_signature_with_key(TEST_KEY, &data, SIGNATURE));
    }

    #[test]
    fn a_changed_signature_is_refused() {
        let flipped = SIGNATURE.replacen("RUTxgfJdPIuIrj8x", "RUTxgfJdPIuIrj8y", 1);
        assert!(!verify_signature_with_key(TEST_KEY, DATA, &flipped));
        let comment = SIGNATURE.replace("canvelis 0.3.0", "canvelis 9.9.9");
        assert!(!verify_signature_with_key(TEST_KEY, DATA, &comment));
    }

    #[test]
    fn another_key_or_garbage_is_refused() {
        assert!(!verify_signature_with_key(OTHER_KEY, DATA, SIGNATURE));
        assert!(!verify_signature(DATA, SIGNATURE), "the release key did not sign the test data");
        assert!(!verify_signature_with_key(TEST_KEY, DATA, "not a signature"));
        assert!(!verify_signature_with_key("not a key", DATA, SIGNATURE));
        assert!(!verify_signature_with_key(TEST_KEY, b"", ""));
    }

    #[test]
    fn the_release_key_is_well_formed() {
        assert!(PublicKey::from_base64(RELEASE_PUBLIC_KEY).is_ok());
    }

    fn temp_file(bytes: &[u8]) -> std::path::PathBuf {
        let path = std::env::temp_dir().join(format!(
            "canvelis-update-{}-{}",
            std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
        ));
        File::create(&path).unwrap().write_all(bytes).unwrap();
        path
    }

    fn sha_of(bytes: &[u8]) -> String {
        Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
    }

    #[test]
    fn a_matching_file_verifies() {
        let path = temp_file(b"canvelis");
        let from_sha256sum = "8410a8a085b61657d25d668ee069fe1cc8f439a0f51fabd218deb0e17102f4af";
        assert!(verify_file(path.to_str().unwrap(), 8, from_sha256sum));
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn changed_short_long_or_missing_files_are_refused() {
        let good = sha_of(b"canvelis");
        let changed = temp_file(b"canvelit");
        assert!(!verify_file(changed.to_str().unwrap(), 8, &good));
        let short = temp_file(b"canveli");
        assert!(!verify_file(short.to_str().unwrap(), 8, &good));
        let long = temp_file(b"canvelis!");
        assert!(!verify_file(long.to_str().unwrap(), 8, &good));
        assert!(!verify_file(long.to_str().unwrap(), 9, &good));
        assert!(!verify_file("/no/such/canvelis/file", 8, &good));
        let upper = temp_file(b"canvelis");
        assert!(!verify_file(upper.to_str().unwrap(), 8, &good.to_uppercase()));
        for path in [changed, short, long, upper] {
            std::fs::remove_file(path).unwrap();
        }
    }
}
