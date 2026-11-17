//! Generated witness calculator library. `witness` computes the final-wire witness, constant one first,
//! from main input values in label order; `from_json` and `wtns_from_json` read input JSON with the
//! reference `--wasm` runtime's rules, as okcircom's witness io does.
pub mod circuit;
pub mod field;
pub mod input;
pub mod prime;
pub mod runtime;
pub mod wtns;

use std::io::Write;

pub use input::Rejection;
pub use runtime::{Fault, Reason};

pub const NAME: &str = circuit::NAME;
/// Main inputs, in label order.
pub static INPUTS: &[runtime::Input] = &circuit::INPUTS;
pub const WIRE_COUNT: usize = circuit::WIRE_COUNT;

/// A canonical residue of the circuit's prime, 32 bytes little-endian.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct FieldElement {
    pub little_endian: [u8; 32],
}

impl FieldElement {
    /// The element, or `None` at or above the prime.
    pub fn from_canonical(little_endian: [u8; 32]) -> Option<FieldElement> {
        field::from_bytes(&little_endian).map(|_| FieldElement { little_endian })
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Error {
    /// A wrong number of input values, or a non-canonical one.
    InvalidInput,
    /// The input protocol rejected the JSON.
    Input(Rejection),
    /// The run faulted.
    Fault(Fault),
}

#[derive(Default)]
pub struct Options<'a> {
    /// Off, signals behave as in the reference's `--wasm` runtime: a read before any store gives zero, a
    /// second store overwrites and a signal never assigned stays zero. On, they fail as
    /// `uninitialized_signal`, `signal_reassigned` and `signal_unassigned`.
    pub strict: bool,
    /// `===` checks; `None` keeps the plan's policy.
    pub constraint_checks: Option<bool>,
    /// Receives `log` output; `None` discards it.
    pub log: Option<&'a mut dyn Write>,
}

/// `calculate` under default options.
pub fn witness(values: &[FieldElement]) -> Result<Vec<FieldElement>, Error> {
    calculate(values, Options::default())
}

/// Runs the circuit on one canonical value per main input, in label order, and returns the final-wire
/// witness.
pub fn calculate(values: &[FieldElement], options: Options) -> Result<Vec<FieldElement>, Error> {
    if values.len() != circuit::INPUTS.len() {
        return Err(Error::InvalidInput);
    }
    let mut canonical = Vec::with_capacity(values.len());
    for value in values {
        canonical.push(field::from_bytes(&value.little_endian).ok_or(Error::InvalidInput)?);
    }
    run(&canonical, options)
}

fn run(values: &[field::Fe], options: Options) -> Result<Vec<FieldElement>, Error> {
    let instances = circuit::BASES.len();
    let mut state = runtime::State {
        signals: vec![field::ZERO; circuit::CELLS],
        assigned: vec![false; circuit::CELLS],
        created: vec![false; instances],
        ran: vec![false; instances],
        remaining: vec![0; instances],
        frames: circuit::FRAME_CELLS.iter().map(|&cells| vec![field::ZERO; cells as usize]).collect(),
        constraint_checks: options.constraint_checks.unwrap_or(circuit::CONSTRAINT_CHECKS),
        strict: options.strict,
        log: options.log,
        fault: Fault::new(Reason::UninitializedSignal),
        depth: 0,
    };
    state.signals[0] = field::ONE;
    state.assigned[0] = true;
    for (input, value) in circuit::INPUTS.iter().zip(values) {
        state.signals[input.cell as usize] = field::to_mont(*value);
        state.assigned[input.cell as usize] = true;
    }
    if circuit::run(&mut state).is_err() {
        return Err(Error::Fault(state.fault));
    }
    if options.strict {
        for (signal, cell) in circuit::CELL_OF.iter().enumerate() {
            if !state.assigned[cell as usize] {
                return Err(Error::Fault(Fault { signal: Some(signal as u32), ..Fault::new(Reason::SignalUnassigned) }));
            }
        }
    }
    Ok(circuit::WIRES
        .iter()
        .map(|cell| FieldElement { little_endian: field::to_bytes(&field::from_mont(state.signals[cell as usize])) })
        .collect())
}

/// Parses input JSON as the reference does, then runs the circuit. Returns the final-wire witness.
pub fn from_json(json: &[u8], options: Options) -> Result<Vec<FieldElement>, Error> {
    let values = input::inputs(json, &circuit::INPUTS).map_err(Error::Input)?;
    run(&values, options)
}

/// `from_json`, encoded as `.wtns` bytes.
pub fn wtns_from_json(json: &[u8], options: Options) -> Result<Vec<u8>, Error> {
    let values = from_json(json, options)?;
    wtns::encode(&values).map_err(|_| Error::InvalidInput)
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_circuit_tables_are_consistent() {
        assert_eq!(super::circuit::CELLS, super::circuit::CELL_OF.rows as usize);
        assert_eq!(super::circuit::WIRES.get(0, 0), 0);
        assert_eq!(super::circuit::WIRE_COUNT, super::circuit::WIRES.rows as usize);
    }
}
