//! The iden3 `.wtns` layout `witness_calculator.js` `calculateWTNSBin` writes: magic `wtns`, version 2,
//! two sections. Section 1 holds n8 (8 bytes per limb: 32, or 8 for goldilocks), the prime and the
//! witness count; section 2 the witness values, each n8 bytes little-endian in standard (not Montgomery)
//! form, in final-wire order. Integers are little-endian; section lengths are u64. A port of okcircom's
//! `src/witness/io/wtns.zig` encoder.
use crate::field;
use crate::FieldElement;

const N8: usize = 8 * field::LIMBS;
pub const MAGIC: &[u8; 4] = b"wtns";
pub const VERSION: u32 = 2;
/// Bytes before the first witness value: magic, version, section count, section 1 (id, length, n8,
/// prime, count) and section 2's id and length.
pub const HEADER_LEN: usize = 4 + 4 + 4 + (4 + 8 + 4 + N8 + 4) + (4 + 8);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EncodeError {
    /// The count field is u32, so more values do not fit.
    CapacityExceeded,
    /// A value at or above the prime.
    NonCanonical,
}

/// The encoded size of `count` values.
pub fn encoded_len(count: usize) -> Result<usize, EncodeError> {
    if count > u32::MAX as usize {
        return Err(EncodeError::CapacityExceeded);
    }
    count.checked_mul(N8).and_then(|values| values.checked_add(HEADER_LEN)).ok_or(EncodeError::CapacityExceeded)
}

/// Encodes final-wire-ordered values, constant one first. Values must be canonical.
pub fn encode(values: &[FieldElement]) -> Result<Vec<u8>, EncodeError> {
    let len = encoded_len(values.len())?;
    if values.iter().any(|value| field::from_bytes(&value.little_endian).is_none()) {
        return Err(EncodeError::NonCanonical);
    }
    let mut bytes = Vec::with_capacity(len);
    bytes.extend_from_slice(MAGIC);
    bytes.extend_from_slice(&VERSION.to_le_bytes());
    bytes.extend_from_slice(&2u32.to_le_bytes());
    bytes.extend_from_slice(&1u32.to_le_bytes());
    bytes.extend_from_slice(&((4 + N8 + 4) as u64).to_le_bytes());
    bytes.extend_from_slice(&(N8 as u32).to_le_bytes());
    bytes.extend_from_slice(&field::to_bytes(&field::MODULUS)[..N8]);
    bytes.extend_from_slice(&(values.len() as u32).to_le_bytes());
    bytes.extend_from_slice(&2u32.to_le_bytes());
    bytes.extend_from_slice(&((N8 * values.len()) as u64).to_le_bytes());
    for value in values {
        bytes.extend_from_slice(&value.little_endian[..N8]);
    }
    debug_assert_eq!(bytes.len(), len);
    Ok(bytes)
}
