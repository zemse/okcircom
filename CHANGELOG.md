# Changelog

Notable changes to okcircom. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.1.0] - 2026-12-29

First release.

### Added

- circom 2.2.3's command line, with byte-identical `.r1cs`, `.sym`, `.json`, `.wasm`, `.wat` and C++ output. Known differences are in [COMPATIBILITY.md](https://github.com/zemse/okcircom/blob/main/COMPATIBILITY.md).
- `--wtns input.json` computes the witness without a separate generator.
- `--zig` and `--rust` (or `--witness-rust`) write standalone witness generators; `--witness-cpp` is an alias for `--c`.
- `--okcircomsub` writes a compact substitution log during the compile, and `okcircom o2-substitution` converts an existing `--simplification_substitution` log.
- On a terminal, a progress tree while compiling and the peak RAM after a successful run. `--no-progress` turns both off.
- When an output cannot be written, an extra error line names the file and the reason, beside circom's own message.
- circom's support files for `--c` and `--wasm` are downloaded on first use, checked against pinned SHA-256 digests and cached.
- Binaries for macOS 15 or later and Linux on arm64 and x86_64, and `install.sh` to install and update them.

### Known differences

- The released binaries do not contain circom's parser tables, which are GPL-3.0. A source with a syntax error is still rejected with exit code 1, but the message can differ from circom's.

[Unreleased]: https://github.com/zemse/okcircom/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/zemse/okcircom/releases/tag/v0.1.0
