# okcircom

A drop-in replacement for the [circom](https://github.com/iden3/circom) 2.2.3 compiler, written in Zig. Same command line, same flags and byte-identical output (`.r1cs`, `.sym`, `.json`, `.wasm`, `.wat`, C++; known exceptions in [COMPATIBILITY.md](COMPATIBILITY.md)), many times faster.

## Benchmarks

Real-world circuits, compiled with each project's own build flags. Every okcircom output was checked byte for byte against circom's.

| circuit | constraints | circom | okcircom | speedup |
| --- | --- | --- | --- | --- |
| [anon-aadhaar](https://github.com/anon-aadhaar/anon-aadhaar) verifier | 1,115,080 | 25.9 s, 4.4 GB | 1.23 s, 2.0 GB | 21x |
| [proof-of-twitter](https://github.com/zkemail/proof-of-twitter) | 2,895,077 | 60.2 s, 7.9 GB | 3.39 s, 4.8 GB | 18x |
| [zk-email](https://github.com/zkemail/zk-email-verify) EmailVerifier | 1,570,377 | 32.5 s, 4.7 GB | 1.54 s, 2.6 GB | 21x |
| [railgun](https://github.com/Railgun-Privacy/circuits-v2) 13x01 | | 4.16 s, 1.3 GB | 0.52 s, 0.8 GB | 8x |

Wall time and peak memory, Apple M2 Max, 96 GB, one run each.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/zemse/okcircom/main/install.sh | sh
```

This installs the latest release for macOS 15 or later or Linux (arm64 or x86_64) to `~/.local/bin`, or to `OKCIRCOM_INSTALL_DIR`. Run it again to update. Add `-s -- --version X.Y.Z` after `sh` for a given version. The archives are also on the [releases page](https://github.com/zemse/okcircom/releases), and [CHANGELOG.md](CHANGELOG.md) lists what changed.

To build from source with Zig 0.17.1, which installs `zig-out/bin/okcircom`:

```sh
zig build -Doptimize=ReleaseFast
```

## Usage

```sh
okcircom circuit.circom --r1cs --sym --wasm -l node_modules -o build
```

okcircom takes circom's command line. `okcircom --version` prints `circom compiler 2.2.3 (okcircom 0.1.0)`, so tools checking for circom 2.2.3 still work. Run `okcircom --help` for circom's flags and okcircom's additions. These include witness generation (`--wtns input.json`), standalone Zig or Rust witness generators (`--zig`, `--rust`), the aliases `--witness-cpp` for `--c` and `--witness-rust` for `--rust`, and `okcircom o2-substitution` to compress a `--simplification_substitution` log (1 GB to 14 MB), or `--okcircomsub` to write the compact `.okcircomsub` during the compile. On a terminal okcircom draws a progress tree on stderr while it compiles and erases it before each line it prints, then ends a successful run with its peak RAM; `--no-progress` turns both off, and neither shows when stderr is not a terminal.

`--c` and `--wasm` download circom's support files on first use (cached, SHA-256 pinned). Only circom-identical parse errors still need a circom 2.2.3 checkout ([tools/README.md](tools/README.md)).

## More

- [COMPATIBILITY.md](COMPATIBILITY.md): what is identical to circom and the known differences
- [ARCHITECTURE.md](ARCHITECTURE.md): how the compiler is built

## License

MIT, see [LICENSE](LICENSE).

Inspired by [oksolc](https://github.com/okcontract/oksolc).
