//! Generated witness calculator: `<name> <input.json> <witness.wtns> [--strict] [--repeat N]`. The `.wtns`
//! file is written only when the whole run succeeds. `--strict` faults a signal read before it is
//! assigned, assigned twice or never assigned, which the reference reads as zero, overwrites or leaves
//! zero. `--repeat N` first runs the calculation N more times and prints the median and minimum
//! in-process time (JSON to `.wtns` bytes), then of N runs of the computation alone (parsed inputs to
//! the witness), to stderr. `log` output goes to stdout, as the reference witness runtime prints it.
//!
//! Exit status and stderr:
//!   0  success, nothing printed
//!   1  the input protocol rejected the JSON: the reference runtime's error line, for example
//!      `Error: Too many values for input signal a`
//!   2  the run faulted: `fault: reason=R instance=I function=F block=B instruction=N signal=S span=SRC:START-END`
//!   3  usage error
//!   4  the input or output file cannot be read or written
use std::ffi::OsString;
use std::io::{BufWriter, Write};
use std::process::ExitCode;
use std::time::Instant;
use witness::{Error, Options};

/// The Zig error name okcircom's generated Zig binary prints for the same failure.
fn error_name(error: &std::io::Error) -> String {
    use std::io::ErrorKind;
    match error.kind() {
        ErrorKind::NotFound => "FileNotFound".into(),
        ErrorKind::PermissionDenied => "AccessDenied".into(),
        ErrorKind::IsADirectory => "IsDir".into(),
        ErrorKind::NotADirectory => "NotDir".into(),
        ErrorKind::OutOfMemory => "OutOfMemory".into(),
        kind => format!("{kind:?}"),
    }
}

/// Native stack of the thread that runs the calculation: function calls nest up to `MAX_DEPTH` deep, as
/// the interpreter's frames do.
const STACK_SIZE: usize = 1 << 30;

fn main() -> ExitCode {
    let args = std::env::args_os().collect();
    let worker = std::thread::Builder::new().stack_size(STACK_SIZE).spawn(move || {
        let mut out = BufWriter::new(std::io::stdout().lock());
        let mut err = BufWriter::new(std::io::stderr().lock());
        let status = calculate(&mut out, &mut err, args);
        let _ = out.flush();
        let _ = err.flush();
        status
    });
    ExitCode::from(worker.ok().and_then(|thread| thread.join().ok()).unwrap_or(5))
}

fn calculate(out: &mut dyn Write, err: &mut dyn Write, args: Vec<OsString>) -> u8 {
    let mut strict = false;
    let mut repeat = 0;
    let mut usage = args.len() < 3;
    let mut at = 3;
    while !usage && at < args.len() {
        if args[at] == "--strict" && !strict {
            strict = true;
        } else if args[at] == "--repeat" && repeat == 0 && at + 1 < args.len() {
            at += 1;
            repeat = witness::input::parse_unsigned(args[at].as_encoded_bytes()).unwrap_or(0) as usize;
            usage = repeat == 0;
        } else {
            usage = true;
        }
        at += 1;
    }
    if usage {
        let _ = writeln!(err, "usage: {} <input.json> <witness.wtns> [--strict] [--repeat N]", witness::NAME);
        return 3;
    }
    let json = match std::fs::read(&args[1]) {
        Ok(json) => json,
        Err(error) => {
            let _ = writeln!(err, "error: cannot read {}: {}", args[1].to_string_lossy(), error_name(&error));
            return 4;
        }
    };
    if repeat > 0 {
        let mut times = Vec::with_capacity(repeat);
        for _ in 0..repeat {
            let start = Instant::now();
            if witness::wtns_from_json(&json, Options { strict, ..Options::default() }).is_err() {
                break;
            }
            times.push(start.elapsed().as_nanos() as u64);
        }
        if times.len() == repeat {
            let mut compute = Vec::with_capacity(repeat);
            if let Ok(values) = witness::input::inputs(&json, witness::INPUTS) {
                let values: Vec<witness::FieldElement> =
                    values.iter().map(|value| witness::FieldElement { little_endian: witness::field::to_bytes(value) }).collect();
                for _ in 0..repeat {
                    let start = Instant::now();
                    if witness::calculate(&values, Options { strict, ..Options::default() }).is_err() {
                        break;
                    }
                    compute.push(start.elapsed().as_nanos() as u64);
                }
            }
            times.sort_unstable();
            compute.sort_unstable();
            let _ = write!(err, "time: runs={} median_ms={:.3} min_ms={:.3}", repeat, times[repeat / 2] as f64 / 1e6, times[0] as f64 / 1e6);
            if compute.len() == repeat {
                let _ = write!(err, " compute_median_ms={:.3} compute_min_ms={:.3}", compute[repeat / 2] as f64 / 1e6, compute[0] as f64 / 1e6);
            }
            let _ = writeln!(err);
        }
    }
    let result = witness::wtns_from_json(&json, Options { strict, log: Some(out), ..Options::default() });
    let bytes = match result {
        Ok(bytes) => bytes,
        Err(Error::Input(rejection)) => {
            let _ = rejection.render(err);
            let _ = err.write_all(b"\n");
            return 1;
        }
        Err(Error::Fault(fault)) => {
            let _ = writeln!(err, "fault: {fault}");
            return 2;
        }
        Err(Error::InvalidInput) => {
            let _ = writeln!(err, "error: invalid input");
            return 1;
        }
    };
    if let Err(error) = std::fs::write(&args[2], bytes) {
        let _ = writeln!(err, "error: cannot write {}: {}", args[2].to_string_lossy(), error_name(&error));
        return 4;
    }
    0
}
