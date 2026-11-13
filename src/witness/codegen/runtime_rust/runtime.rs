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

/// Decodes `circuit::SITE_WORDS`: six words per site, `u32::MAX` for an absent function or span.
pub fn site_at(site: u32) -> Site {
    let words = &circuit::SITE_WORDS[6 * site as usize..][..6];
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

/// The frame of function code, which belongs to no instance.
pub const NONE: u32 = u32::MAX;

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
    pub assigned: Vec<bool>,
    pub created: Vec<bool>,
    pub ran: Vec<bool>,
    pub remaining: Vec<u32>,
    /// Registers and locals of each chunked body.
    pub frames: Vec<Vec<Fe>>,
    pub constraint_checks: bool,
    pub log: Option<&'a mut dyn Write>,
    pub fault: Fault,
}

/// Records a fault at `site` of `frame` (an instance, or `NONE` in function code).
#[cold]
#[inline(never)]
pub fn fail(s: &mut State, reason: Reason, frame: u32, site: u32, spanned: bool, cell: Option<u32>) -> Halt {
    let at = site_at(site);
    s.fault = Fault {
        reason,
        span: if spanned { at.span } else { None },
        instance: if frame == NONE { None } else { Some(frame) },
        function: at.function,
        block: Some(at.block),
        instruction: Some(at.instruction),
        signal: cell.map(|c| circuit::ORIGINAL[c as usize]),
    };
    Halt
}

#[inline]
pub fn index(s: &mut State, value: Fe, extent: u32, frame: u32, site: u32) -> Step<u32> {
    match field::index(value, extent) {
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
    if !s.assigned[cell as usize] {
        return Err(fail(s, Reason::UninitializedSignal, frame, site, true, Some(cell)));
    }
    Ok(s.signals[cell as usize])
}

#[inline]
pub fn store(s: &mut State, cell: u32, value: Fe, frame: u32, site: u32) -> Step<()> {
    if s.assigned[cell as usize] {
        return Err(fail(s, Reason::SignalReassigned, frame, site, true, Some(cell)));
    }
    s.signals[cell as usize] = value;
    s.assigned[cell as usize] = true;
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

/// `child`, then `load` at `offset` in it.
#[inline(never)]
pub fn load_child(s: &mut State, entry: u32, offset: u32, frame: u32, site: u32) -> Step<Fe> {
    let instance = child(s, entry, frame, site)?;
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
pub fn missing_return(s: &mut State, site: u32) -> Halt {
    s.fault = Fault { function: site_at(site).function, ..Fault::new(Reason::MissingReturn) };
    Halt
}

/// The reference's `log`: arguments separated by one space, values in decimal, then a newline.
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
    for (position, argument) in arguments.iter().enumerate() {
        if position > 0 {
            out.write_all(b" ")?;
        }
        match argument {
            LogArgument::Value(value) => out.write_all(field::decimal(&field::from_mont(*value)).as_bytes())?,
            LogArgument::Text(bytes) => out.write_all(bytes)?,
        }
    }
    out.write_all(b"\n")
}
