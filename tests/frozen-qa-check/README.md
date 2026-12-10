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
- Non-blob tree entries (gitlink `160000`) and symlinks (`120000`) fail closed
  with exit status 2. Binary blobs containing NUL also fail closed.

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

## Identifiers (manifest 1.3.0)

### Baseline (1.1.0)

| id | kind | Why |
|---|---|---|
| `test-fault` | literal | Cargo feature name; guest refuse lines and packaging must not enable it |
| `test fixtures` | literal | Product README states this tree has none |
| `--insecure-dev-keys` | literal | Blueprint conet-node; must not appear in publish scripts |
| `CONET_PRESTART_` | regex | Pattern `CONET_PRESTART_[A-Za-z0-9_]*`; prestart QA env must not leak here |
| `FIXME-QA` | literal | Synthetic QA marker |
| `TEST_HOOK_FLAGS` | literal | Blueprint test-override table name |
| `--features` | literal | Cargo features switch; packaging recipes must not pass it |

### S4 classes (Neon APT-CHK5 → 1.2.0)

| Class | ids (summary) | Why |
|---|---|---|
| 1 | `QA_ENV_MARK`, `qaCamelMark`, `@qa-` | Global QA markers from conet-node blueprint |
| 2 | `--skip-flag`, `--no-verify`, `SKIP_VERIFY_FAMILY` | Skip / bypass / dirty-allow switches. Zero product allowances after dual-mode cleanup |
| 3 | `--allow-unauthenticated`, `--allow-insecure-repositories`, `Acquire::AllowInsecureRepositories`, `AllowUnauthenticated`, `[trusted=yes]` | APT trust-chain bypasses |
| 4 | `http://`, `localhost`, `loopback-addr` | Cleartext / local mock endpoints |
| 5 | `curl-k-insecure`, `verify=False`, `CERT_NONE`, `check_hostname=False` | TLS verify off (lookaround keeps `--insecure-dev-keys` out of `curl-k-insecure`) |
| 6 | `set-x-xtrace`, `DEBUG_STUB_FAMILY`, `--dry-run`, `--test-mode`, `--qa-mode` | Shell xtrace and debug/stub switches |
| 7 | `--trust-model-always`, `gpg-quick-gen-key`, `gpg-batch-gen-key`, `test-dev-dummy-key`, `git-push` | Temp GPG keys and forbidden remote push |
| 8 | `--all-features`, `--no-default-features`, `RUSTFLAGS`, `CARGO_UNSTABLE` | Cargo feature / flag bypasses beyond `--features` |

### Dual-mode cleanup (1.3.0)

| id | kind | Why |
|---|---|---|
| `VALIDATION-ONLY` | literal | Removed informal build mode; product paths and root README must stay clean |
| `--mode` | regex | Narrowed CLI `--mode` (excludes `mkdir`/`install`/`tar --mode=0755` and symbolic modes) |
| `--skip-flag` | regex | Boundary-protected `--skip-[a-z-]+` (same id; pattern tightened in 1.3.0) |

## Allowed forms (the only exemptions)

1. **exact_allowances**: one file path, one identifier, and a `max_hits` count
   equal to the actual hit count (zero slack). Used for this checker directory
   (`tests/frozen-qa-check/identifiers.json` and `README.md`) where listing
   every self-hit as `line_text` would multiply identifiers inside the
   manifest. Path and identifier only; no content binding.
2. **line_allowances**: one file path, one identifier, one exact stripped
   `line_text`, and `max_hits`. Compared by sha256 of stripped text. A changed
   line stops the allowance. Used for product refuse lines and for
   `tests/frozen-qa-check/check.py` structural scan lines.
3. **Structural** (packaging only): `debian/rules` must not contain `--features`
   or `test-fault`. Reported as `structural:recipe-features` /
   `structural:recipe-test-fault`.

**Not allowed:** excluding the whole `tests/frozen-qa-check/` directory from the
scan. The checker scans itself; only the pin forms above exempt hits.

**Not allowed for class 2 / dual-mode:** `line_allowances` / `exact_allowances`
on product paths for `--skip-*`, `VALIDATION-ONLY`, or CLI `--mode`. After
dual-mode cleanup those product hits must stay at zero.

SHA256 coverage for the checker and generator lives in the repository-root
`SHA256SUMS` file, produced by `python3 -I tools/gen-sha256sums.py` (or
`bash tools/gen-sha256sums.sh`). That generator is not exempted here by
`exact_allowances`; it is covered only by the sums file.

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
under the APT-CHK task directory.
