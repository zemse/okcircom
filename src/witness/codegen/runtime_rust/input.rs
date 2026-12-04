//! The input protocol of the reference `--wasm` runtime: `JSON.parse` of the input file, then
//! `witness_calculator.js` `qualify_input`, `fnvHash` lookup in the main-input table, `flatArray` size
//! checks and `normalize` (`BigInt(n) % p`, negatives lifted), and the wasm `setInputSignal` counter.
//! Values are reduced, never rejected for range. Checks run in the reference's order, so the first
//! rejection is the one the reference reports. A port of okcircom's `src/witness/io/input.zig`; the gate
//! checks the two agree.
use crate::field::{self, Fe};
use crate::runtime::Input;
use std::collections::HashMap;
use std::fmt;
use std::io::Write;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    /// `JSON.parse` fails: `SyntaxError: ` and V8's message, held as the subject.
    Syntax,
    /// A null reaches `qualify_input` (`TypeError: Cannot convert undefined or null to object`).
    NullValue,
    /// Flattened array elements of different `typeof` (`Types are not the same in the key K`).
    MixedTypes,
    /// `Not enough values for input signal K`.
    NotEnoughValues,
    /// `Too many values for input signal K`; also any non-empty value under a name the table lacks
    /// while the size the reference reads for it is zero (see `inputs`).
    TooManyValues,
    /// `Signal K not found`: a name the table lacks, read after a negative input (see `inputs`).
    SignalNotFound,
    /// A JSON number that is not an integer, or overflows to Infinity (`RangeError`).
    NotInteger,
    /// A string `BigInt` rejects (`SyntaxError: Cannot convert S to a BigInt`).
    NotBigint,
    /// A set after the wasm counter reached zero, only reachable through aliased bus names
    /// (`Error: Error: Too many signals set.`).
    TooManySignals,
    /// `Not all inputs have been set. Only N out of M`.
    NotAllSet,
    /// Nesting deep enough that `qualify_input` or `flatArray` overflows V8's stack (see `Qualifier`)
    /// (`RangeError: Maximum call stack size exceeded`).
    StackOverflow,
}

/// The first rejection. `subject` is V8's message for `Syntax`, otherwise the qualified key or the
/// string `BigInt` rejected, each lone surrogate as U+FFFD, cut at a character to 65536 bytes.
#[derive(Clone, Debug, PartialEq)]
pub struct Rejection {
    pub reason: Reason,
    pub subject: Vec<u8>,
    /// The rejected JSON number, for `NotInteger`.
    pub number: f64,
    /// Values set and the main-input count, for `NotAllSet`.
    pub set: u64,
    pub total: u64,
}

impl Rejection {
    fn new(reason: Reason, text: &[u8]) -> Rejection {
        let mut len = text.len().min(1 << 16);
        while len < text.len() && len > 0 && text[len] & 0xC0 == 0x80 {
            len -= 1;
        }
        Rejection { reason, subject: text[..len].to_vec(), number: 0.0, set: 0, total: 0 }
    }

    /// The reference's error line as node prints it, for example
    /// `Error: Too many values for input signal a`.
    pub fn render(&self, out: &mut dyn Write) -> std::io::Result<()> {
        let text = &self.subject[..];
        let parts: [&[u8]; 3] = match self.reason {
            Reason::Syntax => [b"SyntaxError: ", text, b""],
            Reason::NullValue => [b"TypeError: Cannot convert undefined or null to object", b"", b""],
            Reason::MixedTypes => [b"Error: Types are not the same in the key ", text, b""],
            Reason::NotEnoughValues => [b"Error: Not enough values for input signal ", text, b""],
            Reason::TooManyValues => [b"Error: Too many values for input signal ", text, b""],
            Reason::SignalNotFound => [b"Error: Signal ", text, b" not found"],
            Reason::NotInteger => {
                return write!(out, "RangeError: The number {} cannot be converted to a BigInt because it is not an integer", js_number(self.number));
            }
            Reason::NotBigint => [b"SyntaxError: Cannot convert ", text, b" to a BigInt"],
            Reason::TooManySignals => [b"Error: Error: Too many signals set.", b"", b""],
            Reason::NotAllSet => return write!(out, "Error: Not all inputs have been set. Only {} out of {}", self.set, self.total),
            Reason::StackOverflow => [b"RangeError: Maximum call stack size exceeded", b"", b""],
        };
        parts.iter().try_for_each(|part| out.write_all(part))
    }
}

/// The error line, with bytes that are not UTF-8 replaced.
impl fmt::Display for Rejection {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut bytes = Vec::new();
        self.render(&mut bytes).map_err(|_| fmt::Error)?;
        f.write_str(&String::from_utf8_lossy(&bytes))
    }
}

/// JavaScript `Number::toString` of a finite non-integer or an infinity.
fn js_number(x: f64) -> String {
    if x.is_infinite() {
        return if x < 0.0 { "-Infinity".into() } else { "Infinity".into() };
    }
    // Shortest round-trip digits as `d.ddde±x`.
    let scientific = format!("{:e}", x.abs());
    let e_at = scientific.find('e').unwrap_or(scientific.len());
    let mut digits: Vec<u8> = scientific.as_bytes()[..e_at].iter().copied().filter(|&c| c != b'.').collect();
    while digits.len() > 1 && digits[digits.len() - 1] == b'0' {
        digits.pop();
    }
    let digits = String::from_utf8_lossy(&digits).into_owned();
    let k = digits.len() as i32;
    let n = scientific[e_at + 1..].parse::<i32>().unwrap_or(0) + 1;
    let mut out = String::new();
    if x < 0.0 {
        out.push('-');
    }
    if k <= n && n <= 21 {
        out.push_str(&digits);
        out.push_str(&"0".repeat((n - k) as usize));
    } else if 0 < n && n <= 21 {
        out.push_str(&digits[..n as usize]);
        out.push('.');
        out.push_str(&digits[n as usize..]);
    } else if -6 < n && n <= 0 {
        out.push_str("0.");
        out.push_str(&"0".repeat((-n) as usize));
        out.push_str(&digits);
    } else {
        out.push_str(&digits[..1]);
        if k > 1 {
            out.push('.');
            out.push_str(&digits[1..]);
        }
        out.push_str(&format!("e{}{}", if n - 1 < 0 { '-' } else { '+' }, (n - 1).abs()));
    }
    out
}

/// A parsed JSON value. Object members are in `Object.keys` order with duplicates merged as `JSON.parse`
/// merges them: the last value at the first key's position. Strings are UTF-16 code units, as in V8.
#[derive(Clone)]
enum Value {
    Null,
    Boolean(bool),
    /// The number's JSON text.
    Number(String),
    String(Vec<u16>),
    Array(Vec<Value>),
    Object(Vec<(Vec<u16>, Value)>),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Object,
    Boolean,
    Number,
    String,
}

impl Value {
    /// JavaScript `typeof`.
    fn kind(&self) -> Kind {
        match self {
            Value::Null | Value::Array(_) | Value::Object(_) => Kind::Object,
            Value::Boolean(_) => Kind::Boolean,
            Value::Number(_) => Kind::Number,
            Value::String(_) => Kind::String,
        }
    }
}

/// V8's `SyntaxError` message.
struct Syntax(String);

/// UTF-16 code units as node writes them to a stream: UTF-8, each lone surrogate as U+FFFD.
fn text(units: &[u16]) -> String {
    String::from_utf16_lossy(units)
}

fn utf16(text: &str) -> Vec<u16> {
    text.encode_utf16().collect()
}

/// An open array (`key` unused) or object, as V8's continuation stack holds it.
#[derive(Default)]
struct Open {
    object: bool,
    key: Vec<u16>,
    items: Vec<Value>,
    members: Vec<(Vec<u16>, Value)>,
    positions: HashMap<Vec<u16>, usize>,
}

/// `JSON.parse` as V8 runs it: the same grammar, and on failure V8's message for the same position.
struct Parser {
    source: Vec<u16>,
    at: usize,
}

impl Parser {
    fn current(&self) -> Option<u16> {
        self.source.get(self.at).copied()
    }

    fn is(&self, c: u8) -> bool {
        self.current() == Some(c as u16)
    }

    fn digit(&self) -> bool {
        matches!(self.current(), Some(0x30..=0x39))
    }

    fn skip_digits(&mut self) {
        while self.digit() {
            self.at += 1;
        }
    }

    fn skip_space(&mut self) {
        while matches!(self.current(), Some(0x20 | 0x09 | 0x0A | 0x0D)) {
            self.at += 1;
        }
    }

    /// `Check`: skips whitespace and consumes `c` if it is next.
    fn check(&mut self, c: u8) -> bool {
        self.skip_space();
        if !self.is(c) {
            return false;
        }
        self.at += 1;
        true
    }

    /// `Expect`: consumes `c` or fails with `message`.
    fn expect(&mut self, c: u8, message: &str) -> Result<(), Syntax> {
        if !self.is(c) {
            return Err(self.fail(message));
        }
        self.at += 1;
        Ok(())
    }

    fn expect_next(&mut self, c: u8, message: &str) -> Result<(), Syntax> {
        self.skip_space();
        self.expect(c, message)
    }

    /// `ReportUnexpectedToken` with a message of its own: `message`, then the cursor's position and V8's line and
    /// column (`\r\n`, `\r` and `\n` end a line).
    fn fail(&self, message: &str) -> Syntax {
        let (mut line, mut line_start, mut index) = (1, 0, 0);
        while index < self.at {
            if self.source[index] == 0x0D && index + 1 < self.at && self.source[index + 1] == 0x0A {
                index += 1;
            }
            if self.source[index] == 0x0D || self.source[index] == 0x0A {
                line += 1;
                line_start = index + 1;
            }
            index += 1;
        }
        Syntax(format!("{message} at position {} (line {line} column {})", self.at, 1 + self.at - line_start))
    }

    /// `ReportUnexpectedCharacter`: the message V8 looks up for the character at the cursor. Context
    /// is the whole source up to 20 units, otherwise 10 units either side of the cursor.
    fn unexpected(&self) -> Syntax {
        let Some(c) = self.current() else {
            return Syntax("Unexpected end of JSON input".into());
        };
        match c {
            0x22 => return self.fail("Unexpected string in JSON"),
            0x2D | 0x30..=0x39 => return self.fail("Unexpected number in JSON"),
            _ => {}
        }
        let source = &self.source[..];
        for special in ["[object Object]", "undefined", "Infinity", "NaN"] {
            if source.iter().copied().eq(special.encode_utf16()) {
                return Syntax(format!("\"{special}\" is not valid JSON"));
            }
        }
        let context = 10;
        let pos = self.at;
        let quoted = if source.len() <= 2 * context {
            format!("\"{}\"", text(source))
        } else if pos < context {
            format!("\"{}\"...", text(&source[..pos + context]))
        } else if pos < source.len() - context {
            format!("...\"{}\"...", text(&source[pos - context..pos + context]))
        } else {
            format!("...\"{}\"", text(&source[pos - context..]))
        };
        Syntax(format!("Unexpected token '{}', {quoted} is not valid JSON", text(&[c])))
    }

    /// `ScanLiteral`, the first character matched already.
    fn literal(&mut self, word: &[u8]) -> Result<(), Syntax> {
        for &c in &word[1..] {
            self.at += 1;
            if !self.is(c) {
                return Err(self.unexpected());
            }
        }
        self.at += 1;
        Ok(())
    }

    /// `ParseJsonNumber`.
    fn number(&mut self) -> Result<Value, Syntax> {
        let start = self.at;
        if self.is(b'-') {
            self.at += 1;
        }
        if self.is(b'0') {
            self.at += 1;
            if self.digit() {
                return Err(self.fail("Unexpected number in JSON"));
            }
        } else {
            if !self.digit() {
                return Err(self.fail("No number after minus sign in JSON"));
            }
            self.skip_digits();
        }
        if self.is(b'.') {
            self.at += 1;
            if !self.digit() {
                return Err(self.fail("Unterminated fractional number in JSON"));
            }
            self.skip_digits();
        }
        if self.is(b'e') || self.is(b'E') {
            self.at += 1;
            if self.is(b'+') || self.is(b'-') {
                self.at += 1;
            }
            if !self.digit() {
                return Err(self.fail("Exponent part is missing a number in JSON"));
            }
            self.skip_digits();
        }
        Ok(Value::Number(text(&self.source[start..self.at])))
    }

    /// `ScanJsonString` after the opening quote.
    fn string(&mut self) -> Result<Vec<u16>, Syntax> {
        let mut units = Vec::new();
        loop {
            let Some(c) = self.current() else {
                return Err(self.fail("Unterminated string in JSON"));
            };
            match c {
                0x22 => break,
                0x5C => {
                    self.at += 1;
                    let escape = match self.current() {
                        Some(escape) if escape <= 0xFF => escape as u8,
                        _ => return Err(self.unexpected()),
                    };
                    units.push(match escape {
                        b'"' | b'\\' | b'/' => escape as u16,
                        b'b' => 0x08,
                        b'f' => 0x0C,
                        b'n' => 0x0A,
                        b'r' => 0x0D,
                        b't' => 0x09,
                        b'u' => {
                            let mut value: u16 = 0;
                            for _ in 0..4 {
                                self.at += 1;
                                match self.current().and_then(|hex| char::from_u32(hex as u32)).and_then(|hex| hex.to_digit(16)) {
                                    Some(digit) => value = value * 16 + digit as u16,
                                    None => return Err(self.fail("Bad Unicode escape in JSON")),
                                }
                            }
                            value
                        }
                        _ => return Err(self.fail("Bad escaped character in JSON")),
                    });
                }
                0x00..=0x1F => return Err(self.fail("Bad control character in string literal in JSON")),
                _ => units.push(c),
            }
            self.at += 1;
        }
        self.at += 1;
        Ok(units)
    }

    /// `ParseJsonValue`, iterative as V8's is, so nesting depth is bounded by memory only.
    fn document(&mut self) -> Result<Value, Syntax> {
        let mut open: Vec<Open> = Vec::new();
        loop {
            self.skip_space();
            let Some(c) = self.current() else {
                return Err(self.unexpected());
            };
            let mut value = match c {
                0x22 => {
                    self.at += 1;
                    Value::String(self.string()?)
                }
                0x2D | 0x30..=0x39 => self.number()?,
                0x7B => {
                    self.at += 1;
                    if self.check(b'}') {
                        Value::Object(Vec::new())
                    } else {
                        self.expect_next(b'"', "Expected property name or '}' in JSON")?;
                        let key = self.string()?;
                        self.expect_next(b':', "Expected ':' after property name in JSON")?;
                        open.push(Open { object: true, key, ..Open::default() });
                        continue;
                    }
                }
                0x5B => {
                    self.at += 1;
                    if self.check(b']') {
                        Value::Array(Vec::new())
                    } else {
                        open.push(Open::default());
                        continue;
                    }
                }
                0x74 => {
                    self.literal(b"true")?;
                    Value::Boolean(true)
                }
                0x66 => {
                    self.literal(b"false")?;
                    Value::Boolean(false)
                }
                0x6E => {
                    self.literal(b"null")?;
                    Value::Null
                }
                _ => return Err(self.unexpected()),
            };
            // Stores the value into the innermost open array or object, closing those that end.
            loop {
                let Some(top) = open.last_mut() else {
                    return Ok(value);
                };
                if top.object {
                    let key = std::mem::take(&mut top.key);
                    match top.positions.get(&key) {
                        Some(&position) => top.members[position].1 = value,
                        None => {
                            top.positions.insert(key.clone(), top.members.len());
                            top.members.push((key, value));
                        }
                    }
                    if self.check(b',') {
                        self.expect_next(b'"', "Expected double-quoted property name in JSON")?;
                        top.key = self.string()?;
                        self.expect_next(b':', "Expected ':' after property name in JSON")?;
                        break;
                    }
                    self.expect(b'}', "Expected ',' or '}' after property value in JSON")?;
                    let mut members = std::mem::take(&mut top.members);
                    // Array-index keys first, ascending; the rest in insertion order.
                    members.sort_by(|a, b| match (array_index(&a.0), array_index(&b.0)) {
                        (Some(x), Some(y)) => x.cmp(&y),
                        (Some(_), None) => std::cmp::Ordering::Less,
                        (None, Some(_)) => std::cmp::Ordering::Greater,
                        (None, None) => std::cmp::Ordering::Equal,
                    });
                    value = Value::Object(members);
                } else {
                    top.items.push(value);
                    if self.check(b',') {
                        break;
                    }
                    self.expect(b']', "Expected ',' or ']' after array element in JSON")?;
                    value = Value::Array(std::mem::take(&mut top.items));
                }
                open.pop();
            }
        }
    }
}

/// `std.fmt.parseUnsigned` in base 10: digits with single `_` separators allowed between them, as
/// okcircom reads array-index keys and `--repeat`.
pub fn parse_unsigned(text: &[u8]) -> Option<u64> {
    if text.is_empty() || text[0] == b'_' || text[text.len() - 1] == b'_' {
        return None;
    }
    let mut value: u64 = 0;
    for &c in text {
        if c == b'_' {
            continue;
        }
        if !c.is_ascii_digit() {
            return None;
        }
        value = value.checked_mul(10)?.checked_add((c - b'0') as u64)?;
    }
    Some(value)
}

/// The array index a canonical numeric key names (`0` to `2^32 - 2`).
fn array_index(key: &[u16]) -> Option<u32> {
    if key.is_empty() || key.len() > 10 || key.iter().any(|&unit| unit > 0x7F) {
        return None;
    }
    let bytes: Vec<u8> = key.iter().map(|&unit| unit as u8).collect();
    if bytes.len() > 1 && bytes[0] == b'0' {
        return None;
    }
    let value = parse_unsigned(&bytes)?;
    if value >= u32::MAX as u64 {
        return None;
    }
    Some(value as u32)
}

/// `JSON.parse` of the file as node reads it: UTF-8, each maximal invalid subsequence as U+FFFD.
fn parse(json: &[u8]) -> Result<Value, Syntax> {
    let mut parser = Parser { source: String::from_utf8_lossy(json).encode_utf16().collect(), at: 0 };
    let root = parser.document()?;
    parser.skip_space();
    if parser.current().is_some() {
        return Err(parser.fail("Unexpected non-whitespace character after JSON"));
    }
    Ok(root)
}

/// `qualify_input` into `input1`: an ordered map from qualified key to the value assigned there.
///
/// It also tracks the reference's JavaScript stack, which the recursion of `qualify_input`,
/// `qualify_input_list` and `flatArray`'s `fillArray` overflows on deep nesting, in quarters of a
/// `fillArray` frame above the first `qualify_input`: an object member costs 14 (`qualify_input`,
/// `forEach` and its callback), a `qualify_input_list` call 7, the `qualify_input` it calls on an
/// element 7, each `fillArray` frame 4, and more than 31182 overflows. Fitted to where the pinned node
/// overflows on nested arrays, nested objects and arrays inside objects; node's own boundary moves by a
/// level with the process's environment (the working directory), and after about 100 nested lists of
/// objects V8 optimizes `qualify_input_list` into smaller frames, which this does not follow.
#[derive(Default)]
struct Qualifier {
    leaves: Vec<(Vec<u16>, Value)>,
    positions: HashMap<Vec<u16>, usize>,
}

const STACK_LIMIT: u32 = 31182;
const MEMBER_FRAMES: u32 = 14;
const LIST_FRAME: u32 = 7;
const FILL_FRAME: u32 = 4;

impl Qualifier {
    fn assign(&mut self, key: Vec<u16>, value: Value) {
        // `input1["__proto__"] = v` sets the prototype, not a key.
        if key == utf16("__proto__") {
            return;
        }
        match self.positions.get(&key) {
            Some(&position) => self.leaves[position].1 = value,
            None => {
                self.positions.insert(key.clone(), self.leaves.len());
                self.leaves.push((key, value));
            }
        }
    }

    /// `qualify_input` with `stack` in use, its own frame included.
    fn qualify(&mut self, prefix: &[u16], value: &Value, stack: u32) -> Result<(), Rejection> {
        if stack > STACK_LIMIT {
            return Err(Rejection::new(Reason::StackOverflow, b""));
        }
        match value {
            Value::Array(_) => {
                if !fill_fits(value, STACK_LIMIT - stack) {
                    return Err(Rejection::new(Reason::StackOverflow, b""));
                }
                let mut flat = Vec::new();
                flatten(&mut flat, value);
                if let Some(first) = flat.first() {
                    let kind = first.kind();
                    if flat[1..].iter().any(|item| item.kind() != kind) {
                        return Err(Rejection::new(Reason::MixedTypes, text(prefix).as_bytes()));
                    }
                    if kind == Kind::Object {
                        return self.qualify_list(prefix, value, stack + LIST_FRAME);
                    }
                }
                self.assign(prefix.to_vec(), value.clone());
                Ok(())
            }
            Value::Null => Err(Rejection::new(Reason::NullValue, b"")),
            Value::Object(members) => {
                for (key, member) in members {
                    let key = if prefix.is_empty() { key.clone() } else { [prefix, &[b'.' as u16][..], &key[..]].concat() };
                    self.qualify(&key, member, stack + MEMBER_FRAMES)?;
                }
                Ok(())
            }
            _ => {
                self.assign(prefix.to_vec(), value.clone());
                Ok(())
            }
        }
    }

    fn qualify_list(&mut self, prefix: &[u16], value: &Value, stack: u32) -> Result<(), Rejection> {
        if stack > STACK_LIMIT {
            return Err(Rejection::new(Reason::StackOverflow, b""));
        }
        match value {
            Value::Array(items) => {
                for (index, item) in items.iter().enumerate() {
                    self.qualify_list(&[prefix, &utf16(&format!("[{index}]"))[..]].concat(), item, stack + LIST_FRAME)?;
                }
                Ok(())
            }
            _ => self.qualify(prefix, value, stack + LIST_FRAME),
        }
    }
}

/// Whether `flatArray(value)`'s deepest `fillArray` frame fits in `room`.
fn fill_fits(value: &Value, room: u32) -> bool {
    if room < FILL_FRAME {
        return false;
    }
    match value {
        Value::Array(items) => items.iter().all(|item| fill_fits(item, room - FILL_FRAME)),
        _ => true,
    }
}

/// `flatArray`.
fn flatten<'a>(out: &mut Vec<&'a Value>, value: &'a Value) {
    match value {
        Value::Array(items) => items.iter().for_each(|item| flatten(out, item)),
        _ => out.push(value),
    }
}

/// `fnvHash` over the key's UTF-16 code units: FNV-1a 64, one code unit per round.
pub fn fnv(key: &[u16]) -> u64 {
    let mut hash: u64 = 0xCBF29CE484222325;
    for &unit in key {
        hash = (hash ^ unit as u64).wrapping_mul(0x100000001B3);
    }
    hash
}

/// `p - value`, or zero.
fn negate(value: Fe, negative: bool) -> Fe {
    if negative {
        field::neg(value)
    } else {
        value
    }
}

enum NotNumber {
    NotInteger,
    NotBigint,
}

/// `normalize`: `BigInt(n) % p`, lifted when negative.
fn normalize(value: &Value) -> Result<Fe, NotNumber> {
    match value {
        Value::Boolean(b) => Ok(field::small(*b as u64)),
        Value::Number(text) => from_number(text.parse::<f64>().map_err(|_| NotNumber::NotInteger)?),
        Value::String(text) => from_string(text),
        // Unreachable: qualification rejects null and recurses into objects and arrays.
        _ => Err(NotNumber::NotBigint),
    }
}

fn from_number(x: f64) -> Result<Fe, NotNumber> {
    if !x.is_finite() || x.trunc() != x {
        return Err(NotNumber::NotInteger);
    }
    let magnitude = x.abs();
    if magnitude == 0.0 {
        return Ok(field::ZERO);
    }
    let bits = magnitude.to_bits();
    let exponent = (bits >> 52) as i32;
    let mantissa = (bits & ((1 << 52) - 1)) | (1 << 52);
    let shift = exponent - 1075;
    let reduced = if shift < 0 {
        field::small(mantissa >> -shift)
    } else {
        let mut reduced = field::small(mantissa);
        for _ in 0..shift {
            reduced = field::add(reduced, reduced);
        }
        reduced
    };
    Ok(negate(reduced, x < 0.0))
}

/// ECMAScript `StringToBigInt`: surrounding `StrWhiteSpace`, an empty string as zero, a signed decimal,
/// or an unsigned `0x`/`0o`/`0b` literal.
fn from_string(raw: &[u16]) -> Result<Fe, NotNumber> {
    let start = raw.iter().position(|&unit| !js_space(unit)).unwrap_or(raw.len());
    let end = raw.iter().rposition(|&unit| !js_space(unit)).map_or(start, |at| at + 1);
    if start == end {
        return Ok(field::ZERO);
    }
    // Every digit and prefix is ASCII.
    if raw[start..end].iter().any(|&unit| unit > 0x7F) {
        return Err(NotNumber::NotBigint);
    }
    let bytes: Vec<u8> = raw[start..end].iter().map(|&unit| unit as u8).collect();
    let text = &bytes[..];
    let mut digits = text;
    let mut radix: u32 = 10;
    let mut negative = false;
    let prefixed = if text.len() >= 2 && text[0] == b'0' {
        match text[1].to_ascii_lowercase() {
            b'x' => Some(16),
            b'o' => Some(8),
            b'b' => Some(2),
            _ => None,
        }
    } else {
        None
    };
    if let Some(base) = prefixed {
        radix = base;
        digits = &text[2..];
    } else if text[0] == b'+' || text[0] == b'-' {
        negative = text[0] == b'-';
        digits = &text[1..];
    }
    if digits.is_empty() {
        return Err(NotNumber::NotBigint);
    }
    let mut value = field::ZERO;
    for &c in digits {
        let digit = (c as char).to_digit(radix).ok_or(NotNumber::NotBigint)?;
        // `value * radix + digit` modulo p, by doubling and adding.
        let mut product = field::ZERO;
        for bit in (0..32 - radix.leading_zeros()).rev() {
            product = field::add(product, product);
            if (radix >> bit) & 1 != 0 {
                product = field::add(product, value);
            }
        }
        value = field::add(product, field::small(digit as u64));
    }
    Ok(negate(value, negative))
}

fn js_space(c: u16) -> bool {
    matches!(c, 0x09..=0x0D | 0x20 | 0xA0 | 0x1680 | 0x2000..=0x200A | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF)
}

/// One main-input table entry: a qualified name and the inputs it sets, as `main_input_list` builds it.
struct Entry {
    name: String,
    hash: u64,
    inputs: Vec<usize>,
}

/// Builds the table from main inputs in label order: a leaf entry per signal, bus field or bus-array
/// element (`b`, `b[1].x`), then each whole top-level bus (`b`) when no leaf took the name.
fn table(inputs: &[Input]) -> Vec<Entry> {
    let mut entries: Vec<Entry> = Vec::new();
    let mut wholes: Vec<(String, Vec<usize>)> = Vec::new();
    for (position, input) in inputs.iter().enumerate() {
        let full = String::from_utf8_lossy(input.name);
        let name = full.strip_prefix("main.").unwrap_or(&full);
        let mut leaf = name.len();
        while leaf > 0 && name.as_bytes()[leaf - 1] == b']' {
            match name[..leaf].rfind('[') {
                Some(at) => leaf = at,
                None => break,
            }
        }
        let whole = &name[..name.find(['.', '[']).unwrap_or(name.len())];
        match entries.iter_mut().find(|entry| entry.name == name[..leaf]) {
            Some(entry) => entry.inputs.push(position),
            None => entries.push(Entry { name: name[..leaf].to_string(), hash: fnv(&utf16(&name[..leaf])), inputs: vec![position] }),
        }
        if name.contains('.') {
            match wholes.iter_mut().find(|(existing, _)| existing == whole) {
                Some((_, list)) => list.push(position),
                None => wholes.push((whole.to_string(), vec![position])),
            }
        }
    }
    for (whole, list) in wholes {
        if !entries.iter().any(|entry| entry.name == whole) {
            entries.push(Entry { hash: fnv(&utf16(&whole)), name: whole, inputs: list });
        }
    }
    entries
}

/// Parses `json` as the reference does and returns one canonical value per main input, in label order.
/// Aliased bus names can complete the wasm counter while leaving an input unset; such an input is
/// zero, as in the reference's zero-initialized signal memory.
///
/// For a name the table lacks, the wasm `getInputSignalSize` reads the size at address 12, the type
/// word of the Fr scratch element at address 8. It stays zero until `setInputSignal`'s `Fr_toInt`
/// negates an input above (p - 1) / 2 there, which leaves the long-form type, a negative i32. So such a
/// name has size zero before any negative input and is `SignalNotFound` after one. Main's own run
/// (once the counter reaches zero) can rewrite that word; this model ignores it.
pub fn inputs(json: &[u8], main_inputs: &[Input]) -> Result<Vec<Fe>, Rejection> {
    let entries = table(main_inputs);
    let root = parse(json).map_err(|Syntax(message)| Rejection::new(Reason::Syntax, message.as_bytes()))?;
    let mut qualifier = Qualifier::default();
    qualifier.qualify(&[], &root, 0)?;

    let mut values: Vec<Option<Fe>> = vec![None; main_inputs.len()];
    let mut remaining = main_inputs.len() as u64;
    let mut set: u64 = 0;
    let mut negative = false;
    for (key, value) in &qualifier.leaves {
        let hash = fnv(key);
        let targets: &[usize] = match entries.iter().find(|entry| entry.hash == hash) {
            Some(entry) => &entry.inputs,
            None if negative => return Err(Rejection::new(Reason::SignalNotFound, text(key).as_bytes())),
            None => &[],
        };
        let mut flat = Vec::new();
        flatten(&mut flat, value);
        if flat.len() < targets.len() {
            return Err(Rejection::new(Reason::NotEnoughValues, text(key).as_bytes()));
        }
        if flat.len() > targets.len() {
            return Err(Rejection::new(Reason::TooManyValues, text(key).as_bytes()));
        }
        for (item, &target) in flat.iter().zip(targets) {
            let value = normalize(item).map_err(|error| match (error, item) {
                (NotNumber::NotInteger, Value::Number(text)) => {
                    Rejection { number: text.parse::<f64>().unwrap_or(0.0), ..Rejection::new(Reason::NotInteger, b"") }
                }
                (NotNumber::NotInteger, _) => Rejection::new(Reason::NotInteger, b""),
                (NotNumber::NotBigint, Value::String(units)) => Rejection::new(Reason::NotBigint, text(units).as_bytes()),
                (NotNumber::NotBigint, _) => Rejection::new(Reason::NotBigint, b""),
            })?;
            if remaining == 0 {
                return Err(Rejection::new(Reason::TooManySignals, b""));
            }
            values[target] = Some(value);
            negative = negative || field::less(&field::HALF, &value);
            remaining -= 1;
            set += 1;
        }
    }
    if set < main_inputs.len() as u64 {
        return Err(Rejection { set, total: main_inputs.len() as u64, ..Rejection::new(Reason::NotAllSet, b"") });
    }
    Ok(values.into_iter().map(|value| value.unwrap_or(field::ZERO)).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fnv_matches_the_reference_hash() {
        assert_eq!(fnv(&utf16("")), 0xCBF29CE484222325);
        assert_eq!(fnv(&utf16("a")), 0xAF63DC4C8601EC8C);
    }

    #[test]
    fn javascript_number_rendering() {
        for (x, text) in [(1.5, "1.5"), (-0.25, "-0.25"), (1.5e-7, "1.5e-7"), (0.000001, "0.000001"), (1.5e21, "1.5e+21"), (123456.75, "123456.75"), (f64::INFINITY, "Infinity")] {
            assert_eq!(js_number(x), text);
        }
    }
}
