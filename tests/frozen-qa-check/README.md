# frozen-qa-check (conet-node-apt-publish)

Frozen-source QA identifier check for this **shell/Python** APT publish tree.
For one commit it answers: do any QA identifiers appear outside the allowed
forms below?

Design:

- Reads only committed objects of the requested commit (`git ls-tree -r -z`,
  `git cat-file --batch`). Never reads the working tree or built artifacts.
- Python 3 standard library only. Run with `-I`.
- Identifiers and their sources are in `identifiers.json` (`manifest_version`).
- This repository has no Rust. There are no `cfg(test)` / `cfg(feature =
  "test-fault")` gates.

## Usage

```bash
python3 -I tests/frozen-qa-check/check.py \
  --repo /path/to/conet-node-apt-publish \
  --commit <40-hex-or-abbrev>
```

Do not rely on the executable bit. Prefer the interpreter form above (or
`bash tools/gen-sha256sums.sh` for the sums wrapper).

Exit status: `0` = no hits, `1` = one or more hits, `2` = usage or git error.
Output: a header line, one `HIT <file>:<line> <identifier>` line per hit (no
line contents), and a `RESULT PASS|FAIL` line.

## Identifiers (manifest 1.0.0)

| id | kind | Why |
|---|---|---|
| `test-fault` | literal | Cargo feature name; guest refuse lines and packaging must not enable it |
| `test fixtures` | literal | Product README states this tree has none |
| `--insecure-dev-keys` | literal | Blueprint conet-node; must not appear in publish scripts |
| `CONET_PRESTART_` | literal | Brief: prestart QA env prefix must not leak here |
| `FIXME-QA` | literal | Synthetic QA marker |
| `TEST_HOOK_FLAGS` | literal | Blueprint test-override table name |
| `--features` | literal | Cargo features switch; packaging recipes must not pass it |

## Allowed forms (the only exemptions)

1. **exact_allowances**: one file path, one identifier, and a `max_hits` count.
   Used for this checker directory (`tests/frozen-qa-check/*`) and for
   `tools/gen-sha256sums.*`. Path and identifier only; no content binding.
2. **line_allowances**: one file path, one identifier, one exact stripped
   `line_text`, and `max_hits`. Compared by sha256 of stripped text. A changed
   line stops the allowance.
3. **Structural** (packaging only): `debian/rules` must not contain `--features`
   or `test-fault`. Reported as `structural:recipe-features` /
   `structural:recipe-test-fault`.

**Not allowed:** excluding the whole `tests/frozen-qa-check/` directory from the
scan. The checker scans itself; only the pin forms above exempt hits.

## Product line_allowances (baseline 891958e3)

| Path | Identifier | Line (stripped) |
|---|---|---|
| `guest/build-release.sh` | `test-fault` | `TEST_FAULT_IN_LOG=$(grep -c -F 'feature="test-fault"' "$OUT_DIR/cargo-build-v.log" || true)` |
| `guest/build-release.sh` | `test-fault` | `[ "$TEST_FAULT_IN_LOG" -eq 0 ] || die "build log names feature test-fault $TEST_FAULT_IN_LOG times"` |
| `guest/build-release.sh` | `test-fault` | `TEST_FAULT_IN_TREE=$(grep -c 'test-fault' "$OUT_DIR/cargo-tree-features.txt" || true)` |
| `guest/build-release.sh` | `test-fault` | `[ "$TEST_FAULT_IN_TREE" -eq 0 ] || die "feature tree names test-fault $TEST_FAULT_IN_TREE times"` |
| `README.md` | `test fixtures` | `no keys, no addresses and no test fixtures.` |

These lines **refuse** QA features or document their absence. They are not
fixtures. Changing the line text removes the allowance.

## Blueprint

Adapted from conet-node `tests/frozen-qa-check/` (shell/py subset only; Rust
gates omitted). Selftest and negative fixtures live outside this repository
under the APT-CHK1 task directory.
