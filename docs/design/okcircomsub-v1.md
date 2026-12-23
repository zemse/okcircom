# `.okcircomsub` substitution log file, v1

Status: implemented. An okcircom command, outside Circom: `okcircom o2-substitution` converts the substitution log `--simplification_substitution` writes, `<stem>_substitutions.json`, to and from `.okcircomsub`, a compact binary form small enough to commit in its place. It reads the log of Circom 2.2.3 or okcircom, at `--O2` or `--O1` (one format). The compile flag `--okcircomsub` writes the same file directly.

## Command

- `okcircom o2-substitution --from-circom IN.json OUT.okcircomsub` packs a log; `--to-circom IN.okcircomsub OUT.json` unpacks one. Exactly one of the two flags, then the input and output paths, as Circom takes its input as a positional path; `--` ends the flags. `-h`, `--help` prints its help.
- `o2-substitution` as the first argument selects the command; any other first argument is Circom's command line, unchanged. A circuit file named `o2-substitution` (no `.circom`) is then out of reach.
- On success it prints `Written successfully: OUT` and exits 0. The output is written to a temporary file and renamed into place, so a failure leaves any file at `OUT` as it was.
- Failures exit 1 with one `okcircom: error[...]` line: `InvalidArgument` (usage), the file error (`FileNotFound`, ...), `InvalidLog` with the line and column (``line 3, column 12: expected `"`: bad.json``), `InvalidFormat` or `UnsupportedVersion` for a `.okcircomsub` (naming the stream at fault).

## Compile flag

- `--okcircomsub` (okcircom extension) writes `<stem>.okcircomsub` beside the other outputs at `--O0`, `--O1` and `--O2`, with or without `--simplification_substitution`, whose JSON stays Circom's default output. Its bytes are those `--from-circom` packs from the `<stem>_substitutions.json` of the same run; at `--O0` that is the empty log.
- It is packed from the log the run holds, not from the JSON text, so `--okcircomsub` alone never renders the JSON (1 GB for private-b). Like the JSON, it is the same for every `--threads` count.
- Its `Written successfully:` line comes after Circom's lines and after `--json-bin`'s; it takes no part in Circom's spelling suggestions.
- `--to-circom` on it gives the run's JSON with its entries in signal order: okcircom's JSON keeps its own pinned entry order (COMPATIBILITY.md §9), which the file does not record.

## What it carries

- The log's lines, not their order: Circom writes the entries in its hash map order, which differs run to run. `--to-circom` writes the entries sorted by signal, a repeated signal's entries by their line text; each entry's terms stay in the log's order.
- Guarantees, each tested: unpacking gives the same multiset of lines as the packed log (separators aside); logs with the same multiset of lines, in any order, pack to the same bytes; the unpacked log is byte stable and packs back to the same bytes; a malformed log or a bad, truncated or corrupt file is rejected with a message, never a panic or a partial output.

## Log layout accepted

- Circom's exactly: `{\n`, then one line per entry joined by `,\n`, then `\n}`, with no final newline (one is accepted). No entries is `{\n}`.
- An entry is `"<signal>" : {"<signal>":"<coefficient>",...}`, with ` : ` after the key and no spaces inside; `{}` is an empty entry. A signal may appear as the key of two entries (private-f's `"224" : {}`); both are kept.
- Signals are canonical decimals up to 2^64 - 1; coefficients canonical decimals up to 2^256 - 1, whatever the prime (no prime is assumed or recorded). Anything else, such as other whitespace or escapes, is rejected.

## Layout

All integers are unsigned LEB128 (`varint`) in their shortest form.

| Part | Bytes |
| --- | --- |
| magic | `ocsb` |
| version | 1 byte, `1` |
| stream lengths | 5 varints, the byte length of each stream below |
| streams | 5 zlib streams (RFC 1950), in this order, ending the file |

| Stream | Inflated contents |
| --- | --- |
| coefficients | count `K`, then `K` values, each a length byte `L` (at most 32) then `L` bytes little endian, no trailing zero bytes; zero is `L = 0` |
| keys | entry count `N`, then `N` key gaps: each entry's signal minus the previous one's (the first from 0) |
| lengths | `N` term counts |
| signals | per term, zigzag of the signal minus the previous term's signal, the first from the entry's own signal (wrapping 64 bit) |
| indexes | per term, its coefficient's index in the table |

- Coefficient table: each distinct value once, most used first, ties by smaller value first, as in `--json-bin` (docs/design/constraints-bin-v1.md).
- One stream per column, so each deflates alone and the reader inflates all five side by side without holding them.
- `std.compress.flate` at level 6, pinned, so the bytes depend on the log's lines alone (and on Zig 0.17.1's compressor; a reader takes any valid zlib stream). Level 9 saves 0.4% on the 1 GB log below, not worth it.
- A reader rejects a bad magic or version, stream lengths that do not add up to the file, a stream that fails its checksum, ends early or has data after its last value, a number past 2^64 - 1 or not in its shortest form, a key past 2^64 - 1, a coefficient wider than 32 bytes or with a trailing zero byte, and an index past the table.

## Code

- `src/output/okcircomsub.zig` (depends on `std` alone): `pack` checks the whole log in one pass (counting each coefficient's uses and noting each entry's line start), sorts the entries by key packed with the line start in one integer, then reads each entry again in that order into the five compressors; `unpack` streams the log out.
- `packEntries` writes the same bytes from a log held as entries (key, then terms in ascending signal order) without its text: one pass counts the coefficients, then the entries are sorted by key packed with their index, a repeated key's entries by their printed line; both share the five stream writer (`Columns`). `json.substitutionsPacked` feeds it the run's log as `json.substitutions` would print it.
- The command is `substitutionCommand` in `src/root.zig`, its arguments `cli.parseSubstitution`; the flag is `cli.Command.okcircomsub`, packed in `debugFiles` and published after `--json-bin`'s file.

## Sizes

Bytes; times and peak footprint (`/usr/bin/time -l`) of a ReleaseFast build on this machine.

| Log | Entries | Terms | Distinct coefficients | JSON | `.okcircomsub` | Ratio |
| --- | --- | --- | --- | --- | --- | --- |
| private-b O2 | 9,607,743 | 18,759,900 | 188,486 | 1,032,429,535 | 13,564,846 | 76x |
| private-f O2 | 94,991 | 1,981,365 | 21,885 | 167,108,189 | 1,194,911 | 140x |

| Stream | private-b inflated | deflated | private-f inflated | deflated |
| --- | --- | --- | --- | --- |
| coefficients | 6,206,792 | 6,011,912 | 716,338 | 664,163 |
| keys | 9,608,733 | 21,624 | 95,002 | 1,384 |
| lengths | 9,620,743 | 30,551 | 95,006 | 3,069 |
| signals | 40,983,748 | 3,985,244 | 2,290,567 | 323,265 |
| indexes | 27,950,948 | 3,515,492 | 3,241,051 | 203,012 |

- The table is 44% of the deposit file and 56% of burn's: field elements look random, so deflate takes little off them.
- private-b: packing takes 2.3 s (2.2 s user) with a 1.14 GB peak, 1.03 GB of it the log read whole; unpacking takes 3.8 to 4.3 s with a 32 MB peak.
- private-f: 0.22 s and 176 MB to pack, 0.46 s and 8.4 MB to unpack.
- Both round trip to the same multiset of lines as the original Circom file, and the unpacked log packs to the same bytes.
