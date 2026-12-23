use crate::wire_entries::WIRE_ENTRIES;

const VERSION: [u8; 17] = version_of(WIRE_ENTRIES);

/// The wire contract's fingerprint: the daemon must have the same one,
/// exactly (`kConduitProtocolVersion` in `packages/conduit_protocol`). The sum
/// of the wire entries, as Dart adds up its own.
pub const PROTOCOL_VERSION: &str = match std::str::from_utf8(&VERSION) {
    Ok(version) => version,
    Err(_) => panic!("hex digits are UTF-8"),
};

/// `wire-` and the low 48 bits of the sum of `entries` as twelve hex digits.
const fn version_of(entries: &[u64]) -> [u8; 17] {
    let mut sum = 0u64;
    let mut i = 0;
    while i < entries.len() {
        sum = sum.wrapping_add(entries[i]);
        i += 1;
    }
    let mut version = *b"wire-000000000000";
    let mut digit = 0;
    while digit < 12 {
        version[16 - digit] = b"0123456789abcdef"[(sum >> (4 * digit)) as usize & 15];
        digit += 1;
    }
    version
}

#[cfg(test)]
mod tests {
    use super::*;

    fn version(entries: &[u64]) -> String {
        String::from_utf8(version_of(entries).to_vec()).unwrap()
    }

    /// The same sums as in Dart's `protocol_version_test.dart`.
    #[test]
    fn entries_add_up_as_in_dart() {
        assert_eq!(version(&[]), "wire-000000000000");
        assert_eq!(version(&[0xffff_ffff_ffff, 0xabc]), "wire-000000000abb");
        assert_eq!(version(&[0x0123_4567_89ab, 1]), "wire-0123456789ac");
    }

    #[test]
    fn one_changed_entry_changes_the_version() {
        let mut entries = WIRE_ENTRIES.to_vec();
        assert_eq!(version(&entries), PROTOCOL_VERSION);
        entries[0] ^= 1;
        assert_ne!(version(&entries), PROTOCOL_VERSION);
    }

    #[test]
    fn the_table_is_darts() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../packages/conduit_protocol/lib/src/generated/wire_entries.dart"
        );
        let dart: Vec<u64> = std::fs::read_to_string(path)
            .unwrap()
            .lines()
            .filter_map(|line| line.trim_end_matches(',').split_once("': 0x"))
            .map(|(_, hex)| u64::from_str_radix(hex, 16).unwrap())
            .collect();
        assert_eq!(WIRE_ENTRIES, dart);
    }
}
