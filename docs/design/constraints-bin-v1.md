# `--json-bin` constraints file, v1

Status: implemented. An okcircom extension, outside Circom: `--json-bin` writes `<stem>_constraints.bin` into the output directory, the `--json` rows in a compact binary form. `--json` itself stays byte-identical to the reference; the two flags are independent and may be combined. The reader prints the exact `--json` text back.

## What it carries

- Exactly what `<stem>_constraints.json` carries: the same rows in the same order, each `[A, B, C]`, each combination's terms keyed by the same wire numbers, ascending, with the same field values. Nothing else (no header counts, labels or symbols).
- At every optimization level and every prime. Where the reference's row order varies (COMPATIBILITY.md §9), the file holds the order okcircom's `--json` of the same run prints.
- The `Written successfully:` line for it comes after Circom's own lines, with the other extensions'.

## Layout

All integers are unsigned LEB128 (`varint`) unless sized.

| Part | Bytes |
| --- | --- |
| magic | `ocjb` |
| version | 1 byte, `1` |
| prime | 1 byte, the `--prime` name's index in `bn128, bls12377, bls12381, goldilocks, grumpkin, pallas, secq256r1, vesta` |
| field width | 1 byte, the `.r1cs` coefficient width (8 for goldilocks, else 32) |
| body | 1 byte: `0` plain, `1` the plain body as one zlib stream (RFC 1950) |
| coefficient count `K` | varint |
| `K` coefficients | each a length byte `L` (at most the field width) then `L` bytes little endian, no trailing zero bytes; zero is `L = 0` |
| row count `N` | varint |
| `N` rows | A, B then C, each a term count `T` then `T` terms |
| term | wire gap, coefficient index (varints) |

- Coefficient table: each distinct value once, most used first, ties by smaller value first, so the common ones (`1`, `p - 1`, small multiples) take one-byte indexes. The order is a function of the rows alone, so the file is deterministic.
- Wire gap: the first term's wire itself, then each next wire minus the previous wire minus 1 (wires strictly ascend within a combination).
- A reader rejects a bad magic, an unknown version, prime or body byte, a coefficient wider than the field, an index past the table, a wire past `u64`, a truncated file and bytes after the last row (or after the zlib stream).
- `--json-bin` writes body `1` with `std.compress.flate` at its default level, unless the plain body is no larger (tiny circuits); body `0` also serves readers without zlib.

## Why not `.r1cs`

- `.r1cs` stores every term as a 4-byte wire id plus a full-width coefficient: 36 bytes per term at bn128 however small the value, where most coefficients are `1` or `p - 1`. Here a term is usually 2 to 3 bytes: a one-byte gap and a one-byte table index.
- `.r1cs` also holds the header and the wire-to-label map, which `--json` does not, and orders a combination's terms by Circom's byte-vector order (`termKey`), not by wire number as `--json` does.
- It is a `--json` alternative: the reader reproduces the `--json` bytes, which `.r1cs` cannot be relied on to do without re-sorting and re-printing.

## Reader

- `src/output/constraints_bin_reader.zig` (depends on `std` alone): `Reader` reads the header and table, then one combination at a time; `writeJson` prints the `--json` text, each table value's decimal printed once.
- `zig build constraints-bin -- dump FILE.bin` prints that text; `info FILE.bin` prints prime, rows, terms and table size; `check FILE.bin FILE.json` exits 0 when they match.
- `python3 -c 'import zlib,sys; d=open(sys.argv[1],"rb").read(); print(len(zlib.decompress(d[8:])))' FILE.bin` inflates a body `1` file anywhere zlib exists.

## Gate

`zig build constraints-bin-gate -Doptimize=ReleaseSafe` runs okcircom with `--json-bin` (and `--r1cs`, for sizes) on every accepted case of the json, o2, no_init and o2 variants goldens at every prime and circomlib's `json.json` (O0, O1) and `o2.json`, and requires `dump` of the `.bin` to equal the `.json` of the same run byte for byte: `cases=N round_trip=N failures=0`. `--sizes FILE` writes per-case sizes.

## Sizes

All 5,287 accepted `--json` golden cases, from `constraints-bin-gate --sizes` (bytes; ratios of totals):

| Set | Cases | `--json` | `.r1cs` | `.bin` | json / bin | r1cs / bin |
| --- | --- | --- | --- | --- | --- | --- |
| circomlib O0 | 73 | 207,561,029 | 160,368,864 | 4,905,299 | 42.3x | 32.7x |
| circomlib O1 | 73 | 86,994,323 | 62,757,108 | 2,513,643 | 34.6x | 25.0x |
| circomlib O2 (`--O2`, old heuristics, `--O2round 1`, `2`) | 292 | 457,467,753 | 279,146,580 | 14,207,156 | 32.2x | 19.6x |
| json, o2, no_init, variants corpora, 8 primes | 4,849 | 10,267,366 | 13,095,136 | 808,361 | 12.7x | 16.2x |

Largest cases:

| Case | `--json` | `.r1cs` | `.bin` | json / bin | r1cs / bin |
| --- | --- | --- | --- | --- | --- |
| sha256_448 O0 | 58,841,791 | 46,320,496 | 1,122,271 | 52x | 41x |
| sha256_2 O0 | 29,343,891 | 23,215,788 | 568,257 | 52x | 41x |
| sha256_448 O1, O2 old heuristics | 26,295,388 | 16,485,312 | 367,824 | 71x | 45x |
| sha256_448 O1, `--O2round 1` | 19,767,955 | 14,847,708 | 371,175 | 53x | 40x |
| sha256_448 O1, `--O2` | 19,386,255 | 14,587,860 | 365,247 | 53x | 40x |
| sha256_448 O1 | 18,698,764 | 13,988,736 | 365,984 | 51x | 38x |
| sha256_2 O1, `--O2round 1` | 13,945,628 | 8,686,820 | 206,566 | 68x | 42x |

- The per-case median is 6.7x smaller than `--json`; the smallest ratio, 2.2x, is a 22-byte `--json` file, where the 8-byte header dominates. 1,600 tiny cases keep a plain body.
- The corpora's `.r1cs` exceeds their `--json` because tiny circuits pay its fixed header and label map.

## Alternatives measured

Measured on circomlib wrappers (bytes):

| Case | `--json` | `.r1cs` | body 0 | body 1 (zlib) | xz of body 0 |
| --- | --- | --- | --- | --- | --- |
| sha256_448 O1 | 18,698,764 | 13,988,736 | 1,201,929 | 365,984 | 107,488 |
| sha256_448 O2 | 19,386,255 | 14,587,860 | 1,217,451 | 365,247 | 104,328 |
| eddsaposeidon O1 | 2,203,629 | 1,605,036 | 170,161 | 80,364 (Python zlib -6) | 54,376 |
| eddsaposeidon O2 | 1,935,200 | 1,146,344 | 355,378 | 299,728 (Python zlib -6) | 277,808 |

- zlib takes the plain body down another 1.2x to 3.3x; it is the only compressor Zig's `std` can write (`zstd`, `xz` and `lzma` are decode only), so xz stays out despite its further 3x on repetitive circuits.
- Where O2 leaves many distinct coefficients (eddsaposeidon: 8,035 values, 261 kB of 355 kB), the table dominates and no encoding helps much: field elements look random.
- The first wire of a combination as a signed gap from the previous combination's first wire saves 2% to 9% of the wire bytes before zlib and less after; not worth the extra rule.
- Plain `.r1cs` through zlib (1.08 MB for sha256_448 O1) is 3x the zlib body: the fixed-width terms leave less for deflate to find.
