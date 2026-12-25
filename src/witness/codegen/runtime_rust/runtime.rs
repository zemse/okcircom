//! Witness state and the checked signal, component and arithmetic steps generated code calls. Every
//! check and its order follow the okcircom witness interpreter, so a failing run reports the same fault.
use crate::circuit;
use crate::field::{self, Fe};
use std::fmt;
use std::io::Write;

/// Fault reasons, named as the interpreter's (`witness_runtime.Reason`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    UninitializedSignal,
    SignalReassigned,
    SignalUnassigned,
    IndexOutOfRange,
    ComponentNotCreated,
    ComponentRecreated,
    ComponentRerun,
    InputCounter,
    AssertFailed,
    ConstraintFailed,
    DivisionByZero,
    MissingReturn,
    LogFailed,
    DepthLimit,
}

impl Reason {
    /// The interpreter's name for the reason.
    pub fn name(self) -> &'static str {
        match self {
            Reason::UninitializedSignal => "uninitialized_signal",
            Reason::SignalReassigned => "signal_reassigned",
            Reason::SignalUnassigned => "signal_unassigned",
            Reason::IndexOutOfRange => "index_out_of_range",
            Reason::ComponentNotCreated => "component_not_created",
            Reason::ComponentRecreated => "component_recreated",
            Reason::ComponentRerun => "component_rerun",
            Reason::InputCounter => "input_counter",
            Reason::AssertFailed => "assert_failed",
            Reason::ConstraintFailed => "constraint_failed",
            Reason::DivisionByZero => "division_by_zero",
            Reason::MissingReturn => "missing_return",
            Reason::LogFailed => "log_failed",
            Reason::DepthLimit => "depth_limit",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Span {
    pub source: u32,
    pub start: u32,
    pub end: u32,
}

/// A fault position: the plan block and instruction, the function holding it and its span.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Site {
    pub function: Option<u32>,
    pub block: u32,
    pub instruction: u32,
    pub span: Option<Span>,
}

const ABSENT: u32 = u32::MAX;

/// Decodes `circuit::SITES`: six words per site, `u32::MAX` for an absent function or span.
pub fn site_at(site: u32) -> Site {
    let words: [u32; 6] = std::array::from_fn(|word| circuit::SITES.get(site, word as u32));
    Site {
        function: if words[0] == ABSENT { None } else { Some(words[0]) },
        block: words[1],
        instruction: words[2],
        span: if words[3] == ABSENT {
            None
        } else {
            Some(Span { source: words[3], start: words[4], end: words[5] })
        },
    }
}

/// A table of `rows` rows of `width` words in periodic segments, as okcircom packs it: segment `k`
/// covers rows from `starts[k]` to the next start, and its row `j` (counted from the start) is template
/// row `j % periods[k]` plus `j / periods[k]` times the segment's step, word by word with wrapping. The
/// templates and then the step start at `data[offsets[k]]`.
pub struct Packed {
    pub width: u32,
    pub rows: u32,
    pub starts: &'static [u32],
    pub periods: &'static [u32],
    pub offsets: &'static [u32],
    pub data: &'static [u32],
}

impl Packed {
    pub fn get(&self, row: u32, word: u32) -> u32 {
        let segment = self.starts.partition_point(|&start| start <= row) - 1;
        self.at(segment, row, word)
    }

    fn at(&self, segment: usize, row: u32, word: u32) -> u32 {
        let j = row - self.starts[segment];
        let period = self.periods[segment];
        let base = self.offsets[segment] as usize;
        let template = self.data[base + ((j % period) * self.width + word) as usize];
        let step = self.data[base + (period * self.width + word) as usize];
        template.wrapping_add((j / period).wrapping_mul(step))
    }

    /// The first word of every row, in order.
    pub fn iter(&self) -> PackedIter<'_> {
        PackedIter { table: self, segment: 0, row: 0 }
    }
}

pub struct PackedIter<'a> {
    table: &'a Packed,
    segment: usize,
    row: u32,
}

impl Iterator for PackedIter<'_> {
    type Item = u32;

    fn next(&mut self) -> Option<u32> {
        let table = self.table;
        if self.row >= table.rows {
            return None;
        }
        while self.segment + 1 < table.starts.len() && table.starts[self.segment + 1] <= self.row {
            self.segment += 1;
        }
        let value = table.at(self.segment, self.row, 0);
        self.row += 1;
        Some(value)
    }
}

/// Where a run stopped. Unset fields do not apply; `signal` is an original signal ID.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Fault {
    pub reason: Reason,
    pub span: Option<Span>,
    pub instance: Option<u32>,
    pub function: Option<u32>,
    pub block: Option<u32>,
    pub instruction: Option<u32>,
    pub signal: Option<u32>,
}

impl Fault {
    pub fn new(reason: Reason) -> Fault {
        Fault { reason, span: None, instance: None, function: None, block: None, instruction: None, signal: None }
    }
}

/// One line: `reason=R instance=I function=F block=B instruction=N signal=S span=SRC:START-END`,
/// unset fields as `-`.
impl fmt::Display for Fault {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "reason={}", self.reason.name())?;
        let fields = [
            ("instance", self.instance),
            ("function", self.function),
            ("block", self.block),
            ("instruction", self.instruction),
            ("signal", self.signal),
        ];
        for (name, value) in fields {
            match value {
                Some(value) => write!(f, " {name}={value}")?,
                None => write!(f, " {name}=-")?,
            }
        }
        match self.span {
            Some(span) => write!(f, " span={}:{}-{}", span.source, span.start, span.end),
            None => write!(f, " span=-"),
        }
    }
}

/// A stopped run; the fault is in `State::fault`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Halt;

pub type Step<T> = Result<T, Halt>;

/// Set in the frame of function code, whose other bits are the function ID; any other frame is an
/// instance.
pub const FN: u32 = 1 << 31;

pub struct Input {
    pub name: &'static [u8],
    pub label: u64,
    pub signal: u32,
    pub cell: u32,
    pub public: bool,
}

pub enum LogArgument<'a> {
    Value(Fe),
    Text(&'a [u8]),
}

/// Storage preallocated for one run; nothing allocates while it runs.
pub struct State<'a> {
    pub signals: Vec<Fe>,
    /// Which cells were stored, kept under `strict` only.
    pub assigned: Vec<bool>,
    pub created: Vec<bool>,
    pub ran: Vec<bool>,
    pub remaining: Vec<u32>,
    /// Registers and locals of each chunked body.
    pub frames: Vec<Vec<Fe>>,
    pub constraint_checks: bool,
    /// Faults a read before any store, a second store and (in `run`) a signal never assigned, where the
    /// reference reads zero, overwrites and leaves zero.
    pub strict: bool,
    pub log: Option<&'a mut dyn Write>,
    pub fault: Fault,
    /// Running component bodies and function calls, the interpreter's live frames.
    pub depth: u32,
}

/// The interpreter's `Limits.max_depth`.
pub const MAX_DEPTH: u32 = 1 << 16;

/// A function call's frame, failing as the interpreter does past `MAX_DEPTH` live frames.
#[inline]
pub fn enter(s: &mut State, frame: u32, site: u32) -> Step<()> {
    if s.depth >= MAX_DEPTH {
        return Err(fail(s, Reason::DepthLimit, frame, site, false, None));
    }
    s.depth += 1;
    Ok(())
}

/// Records a fault at `site` of `frame` (an instance, or `FN | function`).
#[cold]
#[inline(never)]
pub fn fail(s: &mut State, reason: Reason, frame: u32, site: u32, spanned: bool, cell: Option<u32>) -> Halt {
    let at = site_at(site);
    s.fault = Fault {
        reason,
        span: if spanned { at.span } else { None },
        instance: if frame & FN != 0 { None } else { Some(frame) },
        function: if frame & FN != 0 { Some(frame & !FN) } else { at.function },
        block: Some(at.block),
        instruction: Some(at.instruction),
        signal: cell.map(|c| circuit::ORIGINAL.get(c, 0)),
    };
    Halt
}

#[inline]
pub fn index(s: &mut State, value: Fe, extent: u32, frame: u32, site: u32) -> Step<u32> {
    index_canonical(s, field::from_mont(value), extent, frame, site)
}

/// `index` of a canonical residue.
#[inline]
pub fn index_canonical(s: &mut State, value: Fe, extent: u32, frame: u32, site: u32) -> Step<u32> {
    match field::index_canonical(value, extent) {
        Some(index) => Ok(index),
        None => Err(fail(s, Reason::IndexOutOfRange, frame, site, true, None)),
    }
}

/// The instance bound at `CHILDREN[entry]`, which must have been created.
#[inline]
pub fn child(s: &mut State, entry: u32, frame: u32, site: u32) -> Step<u32> {
    let instance = circuit::CHILDREN[entry as usize];
    if !s.created[instance as usize] {
        return Err(fail(s, Reason::ComponentNotCreated, frame, site, true, None));
    }
    Ok(instance)
}

/// The instance bound at `CHILDREN[entry]`, created or not: circom creates a component at its
/// declaration, so a load before `c = T()` reads the current values.
#[inline]
pub fn bound(entry: u32) -> u32 {
    circuit::CHILDREN[entry as usize]
}

#[inline]
pub fn base(instance: u32) -> u32 {
    circuit::BASES[instance as usize]
}

#[inline]
pub fn kids(instance: u32) -> u32 {
    circuit::CHILD_STARTS[instance as usize]
}

#[inline]
pub fn load(s: &mut State, cell: u32, frame: u32, site: u32) -> Step<Fe> {
    if s.strict && !s.assigned[cell as usize] {
        return Err(fail(s, Reason::UninitializedSignal, frame, site, true, Some(cell)));
    }
    Ok(s.signals[cell as usize])
}

#[inline]
pub fn store(s: &mut State, cell: u32, value: Fe, frame: u32, site: u32) -> Step<()> {
    if s.strict {
        if s.assigned[cell as usize] {
            return Err(fail(s, Reason::SignalReassigned, frame, site, true, Some(cell)));
        }
        s.assigned[cell as usize] = true;
    }
    s.signals[cell as usize] = value;
    Ok(())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Trigger {
    Unknown,
    Last,
    NotLast,
}

/// Stores a child input and steps its counter; true when the child must run now.
#[inline]
pub fn store_input(s: &mut State, instance: u32, cell: u32, value: Fe, trigger: Trigger, frame: u32, site: u32) -> Step<bool> {
    store(s, cell, value, frame, site)?;
    let at = instance as usize;
    if s.ran[at] || s.remaining[at] == 0 {
        return Err(fail(s, Reason::InputCounter, frame, site, true, Some(cell)));
    }
    s.remaining[at] -= 1;
    match trigger {
        Trigger::NotLast => {
            if s.remaining[at] == 0 {
                return Err(fail(s, Reason::InputCounter, frame, site, true, Some(cell)));
            }
            Ok(false)
        }
        Trigger::Last => {
            if s.remaining[at] != 0 {
                return Err(fail(s, Reason::InputCounter, frame, site, true, Some(cell)));
            }
            Ok(true)
        }
        Trigger::Unknown => Ok(s.remaining[at] == 0),
    }
}

/// Marks `instance` created; true when it has no inputs and must run now.
#[inline]
pub fn create(s: &mut State, instance: u32, inputs: u32, frame: u32, site: u32) -> Step<bool> {
    let at = instance as usize;
    if s.created[at] {
        return Err(fail(s, Reason::ComponentRecreated, frame, site, true, None));
    }
    s.created[at] = true;
    s.remaining[at] = inputs;
    Ok(inputs == 0)
}

/// Marks `instance` run; the caller then calls its body.
#[inline]
pub fn run(s: &mut State, instance: u32, frame: u32, site: u32) -> Step<()> {
    if s.ran[instance as usize] {
        return Err(fail(s, Reason::ComponentRerun, frame, site, false, None));
    }
    s.ran[instance as usize] = true;
    Ok(())
}

/// `bound`, then `load` at `offset` in it.
#[inline(never)]
pub fn load_child(s: &mut State, entry: u32, offset: u32, frame: u32, site: u32) -> Step<Fe> {
    let instance = bound(entry);
    load(s, base(instance) + offset, frame, site)
}

/// `child`, then `store_input` at `offset` in it; returns the child, marked run, when it must run now.
#[inline(never)]
pub fn store_child(s: &mut State, entry: u32, offset: u32, value: Fe, trigger: Trigger, frame: u32, site: u32) -> Step<Option<u32>> {
    let instance = child(s, entry, frame, site)?;
    if !store_input(s, instance, base(instance) + offset, value, trigger, frame, site)? {
        return Ok(None);
    }
    run(s, instance, frame, site)?;
    Ok(Some(instance))
}

/// `create` for the child at `CHILDREN[entry]`; returns it, marked run, when it must run now.
#[inline(never)]
pub fn create_child(s: &mut State, entry: u32, inputs: u32, frame: u32, site: u32) -> Step<Option<u32>> {
    let instance = circuit::CHILDREN[entry as usize];
    if !create(s, instance, inputs, frame, site)? {
        return Ok(None);
    }
    run(s, instance, frame, site)?;
    Ok(Some(instance))
}

#[inline]
pub fn arith(s: &mut State, result: Result<Fe, field::DivisionByZero>, frame: u32, site: u32) -> Step<Fe> {
    match result {
        Ok(value) => Ok(value),
        Err(field::DivisionByZero) => Err(fail(s, Reason::DivisionByZero, frame, site, true, None)),
    }
}

#[inline]
pub fn constraint(s: &mut State, left: Fe, right: Fe, frame: u32, site: u32) -> Step<()> {
    if s.constraint_checks && left != right {
        return Err(fail(s, Reason::ConstraintFailed, frame, site, true, None));
    }
    Ok(())
}

#[inline]
pub fn assert_true(s: &mut State, condition: Fe, frame: u32, site: u32) -> Step<()> {
    if condition == field::ZERO {
        return Err(fail(s, Reason::AssertFailed, frame, site, true, None));
    }
    Ok(())
}

/// The interpreter reports the last instruction it ran here; this names only the function.
#[cold]
pub fn missing_return(s: &mut State, function: u32) -> Halt {
    s.fault = Fault { function: Some(function), ..Fault::new(Reason::MissingReturn) };
    Halt
}

/// The reference's `log` as its witness_calculator.js prints it: values in decimal, text through
/// `log_text`, an item preceded by one space when the line so far is not empty, then a newline.
pub fn log(s: &mut State, arguments: &[LogArgument], frame: u32, site: u32) -> Step<()> {
    let Some(out) = s.log.as_mut() else {
        return Ok(());
    };
    if write(&mut **out, arguments).is_err() {
        return Err(fail(s, Reason::LogFailed, frame, site, false, None));
    }
    Ok(())
}

fn write(out: &mut dyn Write, arguments: &[LogArgument]) -> std::io::Result<()> {
    let mut line = Line { out, empty: true };
    for argument in arguments {
        match argument {
            LogArgument::Value(value) => line.item(field::decimal(&field::from_mont(*value)).as_bytes())?,
            LogArgument::Text(bytes) => log_text(&mut line, bytes)?,
        }
    }
    line.out.write_all(b"\n")
}

/// One `log` line being written. `empty` is whether the reference's buffered line is still "".
struct Line<'a> {
    out: &'a mut dyn Write,
    empty: bool,
}

impl Line<'_> {
    /// Appends one item of decoded bytes, each byte printed as the UTF-8 of the code point it is in
    /// the JS string (`String.fromCharCode` per byte). An item that is exactly a newline ends the line.
    fn item(&mut self, bytes: &[u8]) -> std::io::Result<()> {
        if bytes == b"\n" {
            self.out.write_all(b"\n")?;
            self.empty = true;
            return Ok(());
        }
        if !self.empty {
            self.out.write_all(b" ")?;
        }
        for &byte in bytes {
            if byte < 0x80 {
                self.out.write_all(&[byte])?;
            } else {
                self.out.write_all(&[0xc0 | (byte >> 6), 0x80 | (byte & 0x3f)])?;
            }
        }
        self.empty = self.empty && bytes.is_empty();
        Ok(())
    }
}

/// A `log` string as the reference emits it: the source text split into items of 230 bytes (none
/// when empty), each embedded in a WAT data string, so `\t \n \r \" \' \\`, `\hh` and `\u{h}`
/// escapes apply, and read back up to its first zero byte.
fn log_text(line: &mut Line, source: &[u8]) -> std::io::Result<()> {
    for chunk in source.chunks(230) {
        let mut decoded: Vec<u8> = Vec::with_capacity(chunk.len());
        let mut at = 0;
        'decode: while at < chunk.len() {
            let mut byte = chunk[at];
            at += 1;
            if byte == b'\\' && at < chunk.len() {
                let escape = chunk[at];
                at += 1;
                match escape {
                    b't' => byte = b'\t',
                    b'n' => byte = b'\n',
                    b'r' => byte = b'\r',
                    b'"' | b'\'' | b'\\' => byte = escape,
                    b'u' => match unicode_escape(chunk, &mut at) {
                        Some(code) => {
                            let mut utf8 = [0; 4];
                            let encoded: &[u8] = match char::from_u32(code) {
                                Some(c) => c.encode_utf8(&mut utf8).as_bytes(),
                                None => &[],
                            };
                            for &unit in encoded {
                                if unit == 0 {
                                    break 'decode;
                                }
                                decoded.push(unit);
                            }
                            continue;
                        }
                        None => at -= 1,
                    },
                    _ => {
                        if at < chunk.len() && escape.is_ascii_hexdigit() && chunk[at].is_ascii_hexdigit() {
                            byte = (hex(escape) << 4) | hex(chunk[at]);
                            at += 1;
                        } else {
                            at -= 1;
                        }
                    }
                }
            }
            if byte == 0 {
                break;
            }
            decoded.push(byte);
        }
        line.item(&decoded)?;
    }
    Ok(())
}

fn hex(digit: u8) -> u8 {
    (digit as char).to_digit(16).unwrap_or(0) as u8
}

/// Parses `{h...}` after `\u` at `at`, advancing past it; `None` when malformed. The digits are read
/// as Zig's `std.fmt.parseInt(u21, text, 16)` reads them: an optional sign, `_` between digits.
fn unicode_escape(chunk: &[u8], at: &mut usize) -> Option<u32> {
    if chunk.get(*at) != Some(&b'{') {
        return None;
    }
    let close = *at + chunk[*at..].iter().position(|&c| c == b'}')?;
    let mut text = &chunk[*at + 1..close];
    let mut negative = false;
    if let Some((&sign, rest)) = text.split_first() {
        if sign == b'+' || sign == b'-' {
            negative = sign == b'-';
            text = rest;
        }
    }
    if text.is_empty() || text[0] == b'_' || text[text.len() - 1] == b'_' {
        return None;
    }
    let mut code: u32 = 0;
    for &c in text {
        if c == b'_' {
            continue;
        }
        code = code * 16 + (c as char).to_digit(16)?;
        if code >= 1 << 21 {
            return None;
        }
    }
    if negative && code != 0 {
        return None;
    }
    *at = close + 1;
    Some(code)
}
