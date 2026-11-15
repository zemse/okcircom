//! The input protocol of the reference `--wasm` runtime: `JSON.parse` of the input file, then
//! `witness_calculator.js` `qualify_input`, `fnvHash` lookup in the main-input table, `flatArray` size
//! checks and `normalize` (`BigInt(n) % p`, negatives lifted), and the wasm `setInputSignal` counter.
//! Values are reduced, never rejected for range. Checks run in the reference's order, so the first
//! rejection is the one the reference reports. A port of okcircom's `src/witness/io/input.zig`, whose
//! JSON reader is Zig's strict `std.json.Scanner`; the gate checks the two agree.
use crate::field::{self, Fe};
use crate::runtime::Input;
use std::collections::HashMap;
use std::fmt;
use std::io::Write;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    /// `JSON.parse` fails (`SyntaxError`). Also invalid UTF-8 and unpaired `\u` surrogates, which the
    /// reference decodes or keeps and this parser rejects.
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
}

/// The first rejection. `subject` is the qualified key, or the string `BigInt` rejected, truncated to
/// 256 bytes.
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
        Rejection { reason, subject: text[..text.len().min(256)].to_vec(), number: 0.0, set: 0, total: 0 }
    }

    /// The reference's error line as node prints it, for example
    /// `Error: Too many values for input signal a`. `Syntax` renders without V8's parser detail.
    pub fn render(&self, out: &mut dyn Write) -> std::io::Result<()> {
        let text = &self.subject[..];
        let parts: [&[u8]; 3] = match self.reason {
            Reason::Syntax => [b"SyntaxError", b"", b""],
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
/// merges them: the last value at the first key's position.
#[derive(Clone)]
enum Value {
    Null,
    Boolean(bool),
    /// The number's JSON text.
    Number(String),
    String(String),
    Array(Vec<Value>),
    Object(Vec<(String, Value)>),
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

struct Syntax;

/// Strict RFC 8259 JSON as Zig's `std.json.Scanner` reads it: whitespace is space, tab, line feed and
/// carriage return; `\u` surrogate halves must pair.
struct Parser<'a> {
    text: &'a [u8],
    at: usize,
}

impl Parser<'_> {
    fn skip(&mut self) {
        while self.at < self.text.len() && matches!(self.text[self.at], b' ' | b'\t' | b'\n' | b'\r') {
            self.at += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.text.get(self.at).copied()
    }

    fn literal(&mut self, word: &[u8], value: Value) -> Result<Value, Syntax> {
        if !self.text[self.at..].starts_with(word) {
            return Err(Syntax);
        }
        self.at += word.len();
        Ok(value)
    }

    fn value(&mut self) -> Result<Value, Syntax> {
        self.skip();
        match self.peek().ok_or(Syntax)? {
            b'{' => {
                self.at += 1;
                let mut members: Vec<(String, Value)> = Vec::new();
                let mut positions: HashMap<String, usize> = HashMap::new();
                self.skip();
                if self.peek() == Some(b'}') {
                    self.at += 1;
                } else {
                    loop {
                        self.skip();
                        if self.peek() != Some(b'"') {
                            return Err(Syntax);
                        }
                        let key = self.string()?;
                        self.skip();
                        if self.peek() != Some(b':') {
                            return Err(Syntax);
                        }
                        self.at += 1;
                        let member = self.value()?;
                        match positions.get(&key) {
                            Some(&position) => members[position].1 = member,
                            None => {
                                positions.insert(key.clone(), members.len());
                                members.push((key, member));
                            }
                        }
                        self.skip();
                        match self.peek() {
                            Some(b',') => self.at += 1,
                            Some(b'}') => {
                                self.at += 1;
                                break;
                            }
                            _ => return Err(Syntax),
                        }
                    }
                }
                // Array-index keys first, ascending; the rest in insertion order.
                members.sort_by(|a, b| match (array_index(&a.0), array_index(&b.0)) {
                    (Some(x), Some(y)) => x.cmp(&y),
                    (Some(_), None) => std::cmp::Ordering::Less,
                    (None, Some(_)) => std::cmp::Ordering::Greater,
                    (None, None) => std::cmp::Ordering::Equal,
                });
                Ok(Value::Object(members))
            }
            b'[' => {
                self.at += 1;
                let mut items = Vec::new();
                self.skip();
                if self.peek() == Some(b']') {
                    self.at += 1;
                    return Ok(Value::Array(items));
                }
                loop {
                    items.push(self.value()?);
                    self.skip();
                    match self.peek() {
                        Some(b',') => self.at += 1,
                        Some(b']') => {
                            self.at += 1;
                            return Ok(Value::Array(items));
                        }
                        _ => return Err(Syntax),
                    }
                }
            }
            b'"' => Ok(Value::String(self.string()?)),
            b'-' | b'0'..=b'9' => self.number(),
            b't' => self.literal(b"true", Value::Boolean(true)),
            b'f' => self.literal(b"false", Value::Boolean(false)),
            b'n' => self.literal(b"null", Value::Null),
            _ => Err(Syntax),
        }
    }

    fn digits(&mut self) -> usize {
        let start = self.at;
        while self.peek().is_some_and(|c| c.is_ascii_digit()) {
            self.at += 1;
        }
        self.at - start
    }

    fn number(&mut self) -> Result<Value, Syntax> {
        let start = self.at;
        if self.peek() == Some(b'-') {
            self.at += 1;
        }
        match self.peek() {
            Some(b'0') => self.at += 1,
            Some(b'1'..=b'9') => {
                self.digits();
            }
            _ => return Err(Syntax),
        }
        if self.peek() == Some(b'.') {
            self.at += 1;
            if self.digits() == 0 {
                return Err(Syntax);
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.at += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.at += 1;
            }
            if self.digits() == 0 {
                return Err(Syntax);
            }
        }
        Ok(Value::Number(String::from_utf8_lossy(&self.text[start..self.at]).into_owned()))
    }

    fn hex4(&mut self) -> Result<u32, Syntax> {
        let digits = self.text.get(self.at..self.at + 4).ok_or(Syntax)?;
        let mut value = 0;
        for &c in digits {
            value = value * 16 + (c as char).to_digit(16).ok_or(Syntax)?;
        }
        self.at += 4;
        Ok(value)
    }

    /// A string at the opening quote. The text is valid UTF-8, checked up front.
    fn string(&mut self) -> Result<String, Syntax> {
        self.at += 1;
        let mut out: Vec<u8> = Vec::new();
        loop {
            let c = self.peek().ok_or(Syntax)?;
            self.at += 1;
            match c {
                b'"' => break,
                b'\\' => {
                    let escape = self.peek().ok_or(Syntax)?;
                    self.at += 1;
                    let byte = match escape {
                        b'"' => b'"',
                        b'\\' => b'\\',
                        b'/' => b'/',
                        b'b' => 0x08,
                        b'f' => 0x0C,
                        b'n' => b'\n',
                        b'r' => b'\r',
                        b't' => b'\t',
                        b'u' => {
                            let first = self.hex4()?;
                            let code_point = if (0xD800..0xDC00).contains(&first) {
                                if self.peek() != Some(b'\\') || self.text.get(self.at + 1) != Some(&b'u') {
                                    return Err(Syntax);
                                }
                                self.at += 2;
                                let second = self.hex4()?;
                                if !(0xDC00..0xE000).contains(&second) {
                                    return Err(Syntax);
                                }
                                0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
                            } else if (0xDC00..0xE000).contains(&first) {
                                return Err(Syntax);
                            } else {
                                first
                            };
                            let mut buffer = [0; 4];
                            out.extend_from_slice(char::from_u32(code_point).ok_or(Syntax)?.encode_utf8(&mut buffer).as_bytes());
                            continue;
                        }
                        _ => return Err(Syntax),
                    };
                    out.push(byte);
                }
                0x00..=0x1F => return Err(Syntax),
                _ => out.push(c),
            }
        }
        String::from_utf8(out).map_err(|_| Syntax)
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
fn array_index(key: &str) -> Option<u32> {
    let bytes = key.as_bytes();
    if bytes.is_empty() || bytes.len() > 10 {
        return None;
    }
    if bytes.len() > 1 && bytes[0] == b'0' {
        return None;
    }
    let value = parse_unsigned(bytes)?;
    if value >= u32::MAX as u64 {
        return None;
    }
    Some(value as u32)
}

fn parse(json: &[u8]) -> Result<Value, Syntax> {
    if std::str::from_utf8(json).is_err() {
        return Err(Syntax);
    }
    let mut parser = Parser { text: json, at: 0 };
    let root = parser.value()?;
    parser.skip();
    if parser.at != json.len() {
        return Err(Syntax);
    }
    Ok(root)
}

/// `qualify_input` into `input1`: an ordered map from qualified key to the value assigned there.
#[derive(Default)]
struct Qualifier {
    leaves: Vec<(String, Value)>,
    positions: HashMap<String, usize>,
}

impl Qualifier {
    fn assign(&mut self, key: String, value: Value) {
        // `input1["__proto__"] = v` sets the prototype, not a key.
        if key == "__proto__" {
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

    fn qualify(&mut self, prefix: &str, value: &Value) -> Result<(), Rejection> {
        match value {
            Value::Array(_) => {
                let mut flat = Vec::new();
                flatten(&mut flat, value);
                if let Some(first) = flat.first() {
                    let kind = first.kind();
                    if flat[1..].iter().any(|item| item.kind() != kind) {
                        return Err(Rejection::new(Reason::MixedTypes, prefix.as_bytes()));
                    }
                    if kind == Kind::Object {
                        return self.qualify_list(prefix, value);
                    }
                }
                self.assign(prefix.to_string(), value.clone());
                Ok(())
            }
            Value::Null => Err(Rejection::new(Reason::NullValue, b"")),
            Value::Object(members) => {
                for (key, member) in members {
                    let key = if prefix.is_empty() { key.clone() } else { format!("{prefix}.{key}") };
                    self.qualify(&key, member)?;
                }
                Ok(())
            }
            _ => {
                self.assign(prefix.to_string(), value.clone());
                Ok(())
            }
        }
    }

    fn qualify_list(&mut self, prefix: &str, value: &Value) -> Result<(), Rejection> {
        match value {
            Value::Array(items) => {
                for (index, item) in items.iter().enumerate() {
                    self.qualify_list(&format!("{prefix}[{index}]"), item)?;
                }
                Ok(())
            }
            _ => self.qualify(prefix, value),
        }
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
pub fn fnv(key: &str) -> u64 {
    let mut hash: u64 = 0xCBF29CE484222325;
    for unit in key.encode_utf16() {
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
fn from_string(raw: &str) -> Result<Fe, NotNumber> {
    let text = raw.trim_matches(js_space).as_bytes();
    if text.is_empty() {
        return Ok(field::ZERO);
    }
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

fn js_space(c: char) -> bool {
    matches!(c as u32, 0x09..=0x0D | 0x20 | 0xA0 | 0x1680 | 0x2000..=0x200A | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF)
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
            None => entries.push(Entry { name: name[..leaf].to_string(), hash: fnv(&name[..leaf]), inputs: vec![position] }),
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
            entries.push(Entry { hash: fnv(&whole), name: whole, inputs: list });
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
    let root = parse(json).map_err(|_| Rejection::new(Reason::Syntax, b""))?;
    let mut qualifier = Qualifier::default();
    qualifier.qualify("", &root)?;

    let mut values: Vec<Option<Fe>> = vec![None; main_inputs.len()];
    let mut remaining = main_inputs.len() as u64;
    let mut set: u64 = 0;
    let mut negative = false;
    for (key, value) in &qualifier.leaves {
        let hash = fnv(key);
        let targets: &[usize] = match entries.iter().find(|entry| entry.hash == hash) {
            Some(entry) => &entry.inputs,
            None if negative => return Err(Rejection::new(Reason::SignalNotFound, key.as_bytes())),
            None => &[],
        };
        let mut flat = Vec::new();
        flatten(&mut flat, value);
        if flat.len() < targets.len() {
            return Err(Rejection::new(Reason::NotEnoughValues, key.as_bytes()));
        }
        if flat.len() > targets.len() {
            return Err(Rejection::new(Reason::TooManyValues, key.as_bytes()));
        }
        for (item, &target) in flat.iter().zip(targets) {
            let value = normalize(item).map_err(|error| match (error, item) {
                (NotNumber::NotInteger, Value::Number(text)) => {
                    Rejection { number: text.parse::<f64>().unwrap_or(0.0), ..Rejection::new(Reason::NotInteger, b"") }
                }
                (NotNumber::NotInteger, _) => Rejection::new(Reason::NotInteger, b""),
                (NotNumber::NotBigint, Value::String(text)) => Rejection::new(Reason::NotBigint, text.as_bytes()),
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
        assert_eq!(fnv(""), 0xCBF29CE484222325);
        assert_eq!(fnv("a"), 0xAF63DC4C8601EC8C);
    }

    #[test]
    fn javascript_number_rendering() {
        for (x, text) in [(1.5, "1.5"), (-0.25, "-0.25"), (1.5e-7, "1.5e-7"), (0.000001, "0.000001"), (1.5e21, "1.5e+21"), (123456.75, "123456.75"), (f64::INFINITY, "Infinity")] {
            assert_eq!(js_number(x), text);
        }
    }
}
