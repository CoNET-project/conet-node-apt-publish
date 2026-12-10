# conet-node-apt-publish

Scripts that build and stage the signed APT package for `conet-node`.
This repository holds only the release scripts and this README. It contains no product source,
no keys, no addresses and no test fixtures.

## Contents

| Path | Runs on | Purpose |
|---|---|---|
| `host/seal-source.py` | host | Seals a clean clone of the release commit into `frozen-source.bundle` and `SOURCE-TRANSFER-MANIFEST.json`. |
| `host/stage-and-build.sh` | host | Copies the bundle and guest scripts into one isolated guest, runs the preflight and the build there, and copies the logs back. |
| `host/export-artifacts.sh` | host | Exports the `.deb` and build records, recomputes digests, unpacks the `.deb` and compares both ELF files, and checks the remote release head has not moved. |
| `host/guest-lifecycle.sh` | host | Creates, starts, stops and deletes one task-scoped guest. Records free space and checks for residual listeners. |
| `guest/provision-guest.sh` | guest | Provisioning phase only (network allowed). Installs the cross and Rust toolchains, fetches locked crates and verifies every checksum, and writes the environment manifest. |
| `guest/guest-preflight.sh` | guest | Read-only check before each build. Fails closed if the guest has a default route or any host mount. |
| `guest/build-release.sh` | guest | Offline build from the sealed bundle, packaging with the project's `scripts/build_deb.py`, and the build records. |
| `publish/stage-apt-pages.sh` | host | `prepare` writes the unsigned index files of one suite. `stage` writes the signed files of that suite and the new `.deb` on a new local branch and makes one local commit. It never pushes. |
| `.gitignore` | repo | Ignores only the bytecode caches: `__pycache__/` and `*.pyc`. |

## Run order

1. Provision a guest once with `guest/provision-guest.sh`. This is the only networked step.
2. Create and start a task guest with `host/guest-lifecycle.sh`.
3. Seal a clean clone of the release commit with `host/seal-source.py`.
4. Run `host/stage-and-build.sh`. It runs `guest-preflight.sh`, then `build-release.sh`. Pass `--probe-url` (https) at least once for each URL the guest must not reach, for example `https://crates.io/` and `https://security.ubuntu.com/ubuntu/`. At least one `--probe-url` is always required. The preflight writes each probe result to `BUILD-GUEST-PREFLIGHT.txt`, and a reachable URL fails the run.
5. Run `host/export-artifacts.sh` to export and cross-check the package.
6. Stop and delete the task guest with `host/guest-lifecycle.sh`.
7. For publication, run `publish/stage-apt-pages.sh prepare`, sign the output outside this repository, then run `publish/stage-apt-pages.sh stage` with the public keyring. Pass the same `--suite pilot` or `--suite stable` to both commands. `--suite` has no default. See Suites below.

## Suites

- `--suite stable` and `--suite pilot` each keep their own index under `dists/<suite>/`: `main/binary-amd64/Packages`, `Release`, `InRelease`, `Release.gpg` and `PROVENANCE.json`. Both suites share `pool/main/c/conet-node/`.
- The first pilot publish runs `prepare --suite pilot --init-from-stable`. It copies the general fields of `dists/stable/Release` and sets `Suite`, `Codename` and `Label` to `pilot`, `pilot` and `CoNET-SI Rust Pilot`. It starts from an empty index and an empty `previous` list. It refuses to run if `dists/pilot/` already exists on the base ref. Later pilot publishes run without the flag.
- `--init-from-stable` is valid only with `--suite pilot`.
- `--suite` is required. A missing value, or any value other than `pilot` or `stable`, exits non-zero and prints the usage before any repository or file is touched.
- When the same `.deb` name is already in the pool, `prepare` and `stage` reuse it only if the bytes are identical, for example when promoting a pilot build to stable. `stage` then commits the five index and signature files and does not write the pool. A different file with the same name is refused.
- `stage` refuses a signed set whose `PROVENANCE.json` `index.filename` is not `dists/<suite>/main/binary-amd64/Packages` for the `--suite` given.

## Conventions

- Hosts, users, ports, paths and digests are arguments. Expected digests come from the release record, not from files inside the bundle. Each guest step checks them again.
- `--probe-url` may be repeated and at least one is always required. Each value must be https and contain only `A-Za-z0-9._~:/%+=-`. The guest preflight is a negative control: every probe URL must be refused for the run to pass, and each refusal is recorded in `BUILD-GUEST-PREFLIGHT.txt`. The default-route check always applies.
- The build phase has no network. Guest paths must be absolute and contain only `A-Za-z0-9._/+-`.
- Build settings: `cargo build --release --locked --offline`, cross target only, no feature flags, an empty target directory, a cleared environment, and no path-remapping flags. `build_deb.py` runs with `--timestamp-version`.
- Each build starts from a fresh clone at the same absolute path. A second build at the same path is a separate run.
- The marker list used to scan the binaries is read from the project's `scripts/build_deb.py`, not copied here.
- Outputs keep the `BUILD-RECORD.txt` format from `build_deb.py`. `BUILD-RECORD-EXT.json` adds the source, toolchain, environment and check results. This repository keeps one formal build chain: `BUILD-RECORD-EXT.json` always records `mode=FORMAL`. Validation versus publication is separated by external process (`export-artifacts`, signing outside this repository, and `stage --keyring`), not by a second build mode. `stage` always requires `--keyring` and always runs `gpgv`.

## Assumptions to check on the installed Lima version

- `limactl clone`, `limactl copy INSTANCE:PATH`, `limactl shell`, `limactl start --tty=false`, and `limactl list --json` are used as named above.
- The `cp -c` alternative in `guest-lifecycle.sh` copies the instance directory with APFS clonefile. Use it only if the instance layout is confirmed.
- The cross packages in `provision-guest.sh` must be present in the guest's package archive.

## Not in this repository

- Signing keys, keychain access, and the signing tool. The signing step runs outside this repository.
- The frozen-source checker. It must run on the frozen commit before a build, and its report must be recorded separately.
- Any push to a remote, including release branches and the apt-pages branch.
- Any deployment or installation on a node.
