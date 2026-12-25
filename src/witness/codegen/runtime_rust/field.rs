//! The prime field of `prime.rs` in Montgomery form on `LIMBS` 64-bit limbs (one for goldilocks,
//! four otherwise), and Circom v2.2.3's integer operations on canonical residues. `Fe` holds
//! `x * 2^(64 * LIMBS) mod p`, limbs little-endian; integer and comparison operations convert out of
//! Montgomery form, compute on the residue and convert back.
// Limb loops index several arrays at once, and `1..LIMBS` is empty for one limb.
#![allow(clippy::needless_range_loop, clippy::reversed_empty_ranges)]

pub use crate::prime::{HALF, LIMBS, MODULUS, ONE};
use crate::prime::{BITS, INV, MASK, R2, R3};

/// A Montgomery-form residue, or a canonical one where a function says so, as little-endian limbs.
pub type Fe = [u64; LIMBS];

pub const ZERO: Fe = [0; LIMBS];
/// A sum of two residues fits `Fe`: the top bit of the modulus is clear.
const ROOMY: bool = MODULUS[LIMBS - 1] >> 63 == 0;
/// The CIOS no-carry variant applies: the top limb of p is below `2^63 - 1`.
const NO_CARRY: bool = MODULUS[LIMBS - 1] < (1 << 63) - 1;

/// A zero divisor, or a shift amount at or above 2^64.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DivisionByZero;

/// A small value as a residue.
pub fn small(value: u64) -> Fe {
    let mut out = ZERO;
    out[0] = value;
    out
}

/// `a < b` as integers.
pub fn less(a: &Fe, b: &Fe) -> bool {
    for limb in (0..LIMBS).rev() {
        if a[limb] != b[limb] {
            return a[limb] < b[limb];
        }
    }
    false
}

/// `a + b` modulo 2^(64 * LIMBS), with the carry out.
fn add_raw(a: &Fe, b: &Fe) -> (Fe, bool) {
    let mut out = ZERO;
    let mut carry = false;
    for limb in 0..LIMBS {
        let (sum, first) = a[limb].overflowing_add(b[limb]);
        let (sum, second) = sum.overflowing_add(carry as u64);
        out[limb] = sum;
        carry = first || second;
    }
    (out, carry)
}

/// `a - b` modulo 2^(64 * LIMBS), with the borrow out.
fn sub_raw(a: &Fe, b: &Fe) -> (Fe, bool) {
    let mut out = ZERO;
    let mut borrow = false;
    for limb in 0..LIMBS {
        let (difference, first) = a[limb].overflowing_sub(b[limb]);
        let (difference, second) = difference.overflowing_sub(borrow as u64);
        out[limb] = difference;
        borrow = first || second;
    }
    (out, borrow)
}

fn reduce(a: Fe) -> Fe {
    if less(&a, &MODULUS) {
        a
    } else {
        sub_raw(&a, &MODULUS).0
    }
}

pub fn add(a: Fe, b: Fe) -> Fe {
    let (sum, carry) = add_raw(&a, &b);
    if ROOMY {
        reduce(sum)
    } else if carry || !less(&sum, &MODULUS) {
        sub_raw(&sum, &MODULUS).0
    } else {
        sum
    }
}

pub fn sub(a: Fe, b: Fe) -> Fe {
    let (difference, borrow) = sub_raw(&a, &b);
    if borrow {
        add_raw(&difference, &MODULUS).0
    } else {
        difference
    }
}

pub fn neg(a: Fe) -> Fe {
    if a == ZERO {
        ZERO
    } else {
        sub_raw(&MODULUS, &a).0
    }
}

/// Montgomery product `a * b / 2^(64 * LIMBS) mod p` by CIOS, with the no-carry variant where the
/// modulus allows it.
pub fn mul(a: Fe, b: Fe) -> Fe {
    if NO_CARRY {
        let mut t = ZERO;
        for &b_i in &b {
            let mut s = a[0] as u128 * b_i as u128 + t[0] as u128;
            let mut carry_x = (s >> 64) as u64;
            let low = s as u64;
            let m = low.wrapping_mul(INV);
            s = m as u128 * MODULUS[0] as u128 + low as u128;
            let mut carry_m = (s >> 64) as u64;
            for j in 1..LIMBS {
                s = a[j] as u128 * b_i as u128 + carry_x as u128 + t[j] as u128;
                carry_x = (s >> 64) as u64;
                t[j] = s as u64;
                s = m as u128 * MODULUS[j] as u128 + t[j] as u128 + carry_m as u128;
                carry_m = (s >> 64) as u64;
                t[j - 1] = s as u64;
            }
            t[LIMBS - 1] = carry_m.wrapping_add(carry_x);
        }
        reduce(t)
    } else {
        let mut t = ZERO;
        let mut top: u64 = 0;
        for &b_i in &b {
            let mut carry: u64 = 0;
            for j in 0..LIMBS {
                let s = a[j] as u128 * b_i as u128 + t[j] as u128 + carry as u128;
                t[j] = s as u64;
                carry = (s >> 64) as u64;
            }
            let s = top as u128 + carry as u128;
            top = s as u64;
            let overflow = (s >> 64) as u64;
            let m = t[0].wrapping_mul(INV);
            let mut s = m as u128 * MODULUS[0] as u128 + t[0] as u128;
            carry = (s >> 64) as u64;
            for j in 1..LIMBS {
                s = m as u128 * MODULUS[j] as u128 + t[j] as u128 + carry as u128;
                t[j - 1] = s as u64;
                carry = (s >> 64) as u64;
            }
            s = top as u128 + carry as u128;
            t[LIMBS - 1] = s as u64;
            top = overflow + (s >> 64) as u64;
        }
        if top != 0 || !less(&t, &MODULUS) {
            sub_raw(&t, &MODULUS).0
        } else {
            t
        }
    }
}

pub fn square(a: Fe) -> Fe {
    mul(a, a)
}

/// Factors below this many bits have a product below the modulus: `2 * SMALL_BITS < BITS`.
const SMALL_BITS: u32 = if LIMBS == 1 { 31 } else { 126 };

/// Limb `index` of `a`, zero past its limbs.
#[inline]
fn limb(a: &Fe, index: usize) -> u64 {
    if index < LIMBS {
        a[index]
    } else {
        0
    }
}

/// The product of two canonical residues, canonical: the integer product when both are small,
/// otherwise a Montgomery product (`a * b / R`) taken back up by `R2`.
#[inline]
pub fn mul_canonical(a: Fe, b: Fe) -> Fe {
    if LIMBS == 1 {
        if (a[0] | b[0]) >> SMALL_BITS == 0 {
            return small(a[0] * b[0]);
        }
    } else if (limb(&a, 2) | limb(&b, 2) | limb(&a, 3) | limb(&b, 3)) == 0 && (limb(&a, 1) | limb(&b, 1)) >> (SMALL_BITS - 64) == 0 {
        let (a0, a1, b0, b1) = (a[0] as u128, limb(&a, 1) as u128, b[0] as u128, limb(&b, 1) as u128);
        let low = a0 * b0;
        // Below 2^127: the factors' high limbs are below 2^62.
        let middle = a0 * b1 + a1 * b0 + (low >> 64);
        let high = a1 * b1 + (middle >> 64);
        let words = [low as u64, middle as u64, high as u64, (high >> 64) as u64];
        return std::array::from_fn(|index| words[index]);
    }
    mul(mul(a, b), R2)
}

/// The product of two canonical residues in Montgomery form.
#[inline]
pub fn mul_to_mont(a: Fe, b: Fe) -> Fe {
    mul(mul(a, b), R3)
}

/// Canonical residue to Montgomery form.
pub fn to_mont(canonical: Fe) -> Fe {
    mul(canonical, R2)
}

/// Montgomery form to the canonical residue: the reduction steps of a product by one. Every step
/// keeps the running value at most p, so it fits the limbs.
pub fn from_mont(a: Fe) -> Fe {
    let mut t = a;
    for _ in 0..LIMBS {
        let m = t[0].wrapping_mul(INV);
        let mut carry = ((m as u128 * MODULUS[0] as u128 + t[0] as u128) >> 64) as u64;
        for j in 1..LIMBS {
            let s = m as u128 * MODULUS[j] as u128 + t[j] as u128 + carry as u128;
            t[j - 1] = s as u64;
            carry = (s >> 64) as u64;
        }
        t[LIMBS - 1] = carry;
    }
    reduce(t)
}

fn bit(a: &Fe, index: u32) -> bool {
    (a[(index / 64) as usize] >> (index % 64)) & 1 != 0
}

fn bit_length(a: &Fe) -> u32 {
    for limb in (0..LIMBS).rev() {
        if a[limb] != 0 {
            return 64 * limb as u32 + 64 - a[limb].leading_zeros();
        }
    }
    0
}

/// `base ** exponent` for a canonical exponent; `x ** 0` is one, as in Circom.
pub fn pow(base: Fe, exponent: Fe) -> Fe {
    let mut result = ONE;
    let mut index = bit_length(&exponent);
    while index > 0 {
        index -= 1;
        result = square(result);
        if bit(&exponent, index) {
            result = mul(result, base);
        }
    }
    result
}

/// `a >> bits`, for `0 < bits < 64`.
fn shift_right_small(a: &Fe, bits: u32) -> Fe {
    std::array::from_fn(|at| (a[at] >> bits) | (limb(a, at + 1) << (64 - bits)))
}

/// `x / 2^bits mod p` for `x < p` and `0 < bits < 64`: adds the multiple of p that clears the low
/// `bits` bits, then shifts. The sum stays below `2^64 * p`, and the result below p.
fn halve_by(x: &Fe, bits: u32) -> Fe {
    let m = x[0].wrapping_mul(INV) & ((1 << bits) - 1);
    let mut sum = [0u64; 5];
    let mut carry: u64 = 0;
    for limb in 0..LIMBS {
        let s = m as u128 * MODULUS[limb] as u128 + x[limb] as u128 + carry as u128;
        sum[limb] = s as u64;
        carry = (s >> 64) as u64;
    }
    sum[LIMBS] = carry;
    std::array::from_fn(|limb| (sum[limb] >> bits) | (sum[limb + 1] << (64 - bits)))
}

/// Binary extended Euclid on the Montgomery value `aR`, giving `a^-1 R^-1`; the product with `R^3`
/// is `a^-1 R`. Each run of zero bits shifts out at once. Several times faster than Fermat's
/// `a^(p-2)`.
pub fn inverse(a: Fe) -> Result<Fe, DivisionByZero> {
    if a == ZERO {
        return Err(DivisionByZero);
    }
    let one = small(1);
    let mut u = a;
    let mut v = MODULUS;
    let mut x1 = one;
    let mut x2 = ZERO;
    while u != one && v != one {
        while u[0] & 1 == 0 {
            let bits = u[0].trailing_zeros().min(63);
            u = shift_right_small(&u, bits);
            x1 = halve_by(&x1, bits);
        }
        while v[0] & 1 == 0 {
            let bits = v[0].trailing_zeros().min(63);
            v = shift_right_small(&v, bits);
            x2 = halve_by(&x2, bits);
        }
        if !less(&u, &v) {
            u = sub_raw(&u, &v).0;
            x1 = sub(x1, x2);
        } else {
            v = sub_raw(&v, &u).0;
            x2 = sub(x2, x1);
        }
    }
    Ok(mul(if u == one { x1 } else { x2 }, R3))
}

/// Field `/`: zero for a zero divisor, as the reference's `Fr_div` gives it at run time.
pub fn div(a: Fe, b: Fe) -> Fe {
    match inverse(b) {
        Ok(inverse) => mul(a, inverse),
        Err(DivisionByZero) => ZERO,
    }
}

/// `**` with a Montgomery exponent.
pub fn power(a: Fe, b: Fe) -> Fe {
    pow(a, from_mont(b))
}

pub fn boolean(value: bool) -> Fe {
    if value {
        ONE
    } else {
        ZERO
    }
}

pub fn truth(a: Fe) -> bool {
    a != ZERO
}

fn negative(a: &Fe) -> bool {
    less(&HALF, a)
}

/// Signed order on canonical residues.
pub fn less_canonical(a: &Fe, b: &Fe) -> bool {
    if negative(a) != negative(b) {
        return negative(a);
    }
    less(a, b)
}

/// `a << bits` modulo 2^(64 * LIMBS), for `bits < 64 * LIMBS`.
fn shift_left(a: &Fe, bits: u32) -> Fe {
    let mut out = ZERO;
    let words = (bits / 64) as usize;
    let rest = bits % 64;
    for limb in words..LIMBS {
        out[limb] = a[limb - words] << rest;
        if rest > 0 && limb > words {
            out[limb] |= a[limb - words - 1] >> (64 - rest);
        }
    }
    out
}

/// `a >> bits`, for `bits < 64 * LIMBS`.
fn shift_right(a: &Fe, bits: u32) -> Fe {
    let mut out = ZERO;
    let words = (bits / 64) as usize;
    let rest = bits % 64;
    for limb in 0..LIMBS - words {
        out[limb] = a[limb + words] >> rest;
        if rest > 0 && limb + words + 1 < LIMBS {
            out[limb] |= a[limb + words + 1] << (64 - rest);
        }
    }
    out
}

fn and(a: &Fe, b: &Fe) -> Fe {
    let mut out = ZERO;
    for limb in 0..LIMBS {
        out[limb] = a[limb] & b[limb];
    }
    out
}

/// The amount as a host integer, or `DivisionByZero` at or above 2^64 as the reference reports it.
fn shift_amount(amount: &Fe) -> Result<u64, DivisionByZero> {
    if amount[1..].iter().any(|&limb| limb != 0) {
        return Err(DivisionByZero);
    }
    Ok(amount[0])
}

pub fn shift_left_canonical(a: &Fe, amount: &Fe) -> Result<Fe, DivisionByZero> {
    if less(&HALF, amount) {
        return shift_right_canonical(a, &sub_raw(&MODULUS, amount).0);
    }
    let bits = shift_amount(amount)?;
    if bits >= BITS as u64 {
        return Ok(ZERO);
    }
    let bits = bits as u32;
    Ok(reduce(shift_left(&and(a, &shift_right(&MASK, bits)), bits)))
}

pub fn shift_right_canonical(a: &Fe, amount: &Fe) -> Result<Fe, DivisionByZero> {
    if less(&HALF, amount) {
        return shift_left_canonical(a, &sub_raw(&MODULUS, amount).0);
    }
    let bits = shift_amount(amount)?;
    if bits >= 64 * LIMBS as u64 {
        return Ok(ZERO);
    }
    Ok(shift_right(a, bits as u32))
}

/// The low 128 bits of `a`.
fn low(a: &Fe) -> u128 {
    a[0] as u128 | (a.get(1).copied().unwrap_or(0) as u128) << 64
}

/// Quotient and remainder of canonical residues, `y` nonzero.
fn divide(x: &Fe, y: &Fe) -> (Fe, Fe) {
    if x[1..].iter().all(|&limb| limb == 0) && y[1..].iter().all(|&limb| limb == 0) {
        return (small(x[0] / y[0]), small(x[0] % y[0]));
    }
    if bit_length(x) <= 128 && bit_length(y) <= 128 {
        let (a, b) = (low(x), low(y));
        let (q, r) = (a / b, a % b);
        let (mut quotient, mut remainder) = (small(q as u64), small(r as u64));
        if LIMBS > 1 {
            quotient[LIMBS.min(2) - 1] = (q >> 64) as u64;
            remainder[LIMBS.min(2) - 1] = (r >> 64) as u64;
        }
        return (quotient, remainder);
    }
    let mut quotient = ZERO;
    let mut remainder = ZERO;
    for index in (0..bit_length(x)).rev() {
        remainder = shift_left(&remainder, 1);
        remainder[0] |= bit(x, index) as u64;
        if !less(&remainder, y) {
            remainder = sub_raw(&remainder, y).0;
            quotient[(index / 64) as usize] |= 1 << (index % 64);
        }
    }
    (quotient, remainder)
}

/// `\\` of canonical residues.
pub fn int_div_canonical(x: Fe, y: Fe) -> Result<Fe, DivisionByZero> {
    if y == ZERO {
        return Err(DivisionByZero);
    }
    Ok(divide(&x, &y).0)
}

/// `%` of canonical residues.
pub fn modulo_canonical(x: Fe, y: Fe) -> Result<Fe, DivisionByZero> {
    if y == ZERO {
        return Err(DivisionByZero);
    }
    Ok(divide(&x, &y).1)
}

/// The reference runtime (`Fr_shl`/`Fr_shr`) yields zero where the shift amount converts to no host integer.
pub fn shl_canonical(x: Fe, y: Fe) -> Fe {
    shift_left_canonical(&x, &y).unwrap_or(ZERO)
}

pub fn shr_canonical(x: Fe, y: Fe) -> Fe {
    shift_right_canonical(&x, &y).unwrap_or(ZERO)
}

pub fn bit_and_canonical(x: Fe, y: Fe) -> Fe {
    and(&x, &y)
}

pub fn bit_or_canonical(x: Fe, y: Fe) -> Fe {
    let mut out = ZERO;
    for limb in 0..LIMBS {
        out[limb] = x[limb] | y[limb];
    }
    reduce(out)
}

pub fn bit_xor_canonical(x: Fe, y: Fe) -> Fe {
    let mut out = ZERO;
    for limb in 0..LIMBS {
        out[limb] = x[limb] ^ y[limb];
    }
    reduce(out)
}

pub fn complement_canonical(x: Fe) -> Fe {
    reduce(sub_raw(&MASK, &x).0)
}

pub fn lt_canonical(x: Fe, y: Fe) -> bool {
    less_canonical(&x, &y)
}

pub fn le_canonical(x: Fe, y: Fe) -> bool {
    !less_canonical(&y, &x)
}

pub fn gt_canonical(x: Fe, y: Fe) -> bool {
    less_canonical(&y, &x)
}

pub fn ge_canonical(x: Fe, y: Fe) -> bool {
    !less_canonical(&x, &y)
}

/// One or zero as a canonical residue.
pub fn flag(value: bool) -> Fe {
    small(value as u64)
}

// The operations on Montgomery residues: convert, compute on the canonical residues, convert back.

pub fn int_div(a: Fe, b: Fe) -> Result<Fe, DivisionByZero> {
    int_div_canonical(from_mont(a), from_mont(b)).map(to_mont)
}

pub fn modulo(a: Fe, b: Fe) -> Result<Fe, DivisionByZero> {
    modulo_canonical(from_mont(a), from_mont(b)).map(to_mont)
}

pub fn shl(a: Fe, b: Fe) -> Fe {
    to_mont(shl_canonical(from_mont(a), from_mont(b)))
}

pub fn shr(a: Fe, b: Fe) -> Fe {
    to_mont(shr_canonical(from_mont(a), from_mont(b)))
}

pub fn bit_and(a: Fe, b: Fe) -> Fe {
    to_mont(bit_and_canonical(from_mont(a), from_mont(b)))
}

pub fn bit_or(a: Fe, b: Fe) -> Fe {
    to_mont(bit_or_canonical(from_mont(a), from_mont(b)))
}

pub fn bit_xor(a: Fe, b: Fe) -> Fe {
    to_mont(bit_xor_canonical(from_mont(a), from_mont(b)))
}

pub fn complement(a: Fe) -> Fe {
    to_mont(complement_canonical(from_mont(a)))
}

pub fn eq(a: Fe, b: Fe) -> Fe {
    boolean(a == b)
}

pub fn ne(a: Fe, b: Fe) -> Fe {
    boolean(a != b)
}

pub fn lt(a: Fe, b: Fe) -> Fe {
    boolean(lt_canonical(from_mont(a), from_mont(b)))
}

pub fn le(a: Fe, b: Fe) -> Fe {
    boolean(le_canonical(from_mont(a), from_mont(b)))
}

pub fn gt(a: Fe, b: Fe) -> Fe {
    boolean(gt_canonical(from_mont(a), from_mont(b)))
}

pub fn ge(a: Fe, b: Fe) -> Fe {
    boolean(ge_canonical(from_mont(a), from_mont(b)))
}

pub fn bool_and(a: Fe, b: Fe) -> Fe {
    boolean(a != ZERO && b != ZERO)
}

pub fn bool_or(a: Fe, b: Fe) -> Fe {
    boolean(a != ZERO || b != ZERO)
}

pub fn bool_not(a: Fe) -> Fe {
    boolean(a == ZERO)
}

/// A host index from a residue, or `None` at or above `extent`.
pub fn index(a: Fe, extent: u32) -> Option<u32> {
    index_canonical(from_mont(a), extent)
}

/// `index` of a canonical residue.
pub fn index_canonical(value: Fe, extent: u32) -> Option<u32> {
    if value[1..].iter().all(|&limb| limb == 0) && value[0] < extent as u64 {
        Some(value[0] as u32)
    } else {
        None
    }
}

/// A canonical residue from 32 little-endian bytes, or `None` at or above p.
pub fn from_bytes(bytes: &[u8; 32]) -> Option<Fe> {
    if bytes[8 * LIMBS..].iter().any(|&byte| byte != 0) {
        return None;
    }
    let out: Fe = std::array::from_fn(|limb| {
        let mut word = [0; 8];
        word.copy_from_slice(&bytes[8 * limb..8 * limb + 8]);
        u64::from_le_bytes(word)
    });
    if less(&out, &MODULUS) {
        Some(out)
    } else {
        None
    }
}

/// 32 little-endian bytes of a canonical residue, zero above its limbs.
pub fn to_bytes(a: &Fe) -> [u8; 32] {
    std::array::from_fn(|at| if at < 8 * LIMBS { a[at / 8].to_le_bytes()[at % 8] } else { 0 })
}

/// The decimal digits of a canonical residue.
pub fn decimal(a: &Fe) -> String {
    const CHUNK: u64 = 10_000_000_000_000_000_000;
    let mut value = *a;
    let mut chunks = Vec::new();
    loop {
        let mut remainder: u128 = 0;
        for limb in (0..LIMBS).rev() {
            let current = remainder << 64 | value[limb] as u128;
            value[limb] = (current / CHUNK as u128) as u64;
            remainder = current % CHUNK as u128;
        }
        chunks.push(remainder as u64);
        if value == ZERO {
            break;
        }
    }
    let mut out = chunks.pop().unwrap_or(0).to_string();
    for chunk in chunks.iter().rev() {
        out.push_str(&format!("{chunk:019}"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn montgomery_round_trip_and_identities() {
        let top = sub_raw(&MODULUS, &small(1)).0;
        assert_eq!(from_mont(ONE), small(1));
        assert_eq!(from_mont(to_mont(top)), top);
        assert_eq!(from_mont(mul(to_mont(top), to_mont(top))), small(1));
        assert_eq!(from_mont(add(to_mont(top), to_mont(top))), sub_raw(&top, &small(1)).0);
        assert_eq!(power(ZERO, ZERO), ONE);
        assert_eq!(inverse(to_mont(top)), Ok(to_mont(top)));
        assert_eq!(inverse(ZERO), Err(DivisionByZero));
        assert_eq!(div(ONE, ZERO), ZERO);
        assert_eq!(from_bytes(&to_bytes(&top)), Some(top));
        assert_eq!(decimal(&ZERO), "0");
    }
}
