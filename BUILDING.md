# Building Autokoe

## Requirements

- macOS 15.0 or later (Apple Silicon)
- Xcode with Swift 6.2 or later and Command Line Tools
- Python 3.12 or later
- Git

## Local Build

```bash
git clone https://github.com/RyoyaYahagi/Autokoe.git
cd Autokoe
make local
open ~/Downloads/Autokoe.app
```

`make local` runs `make setup` (`scripts/prepare-local-haas-runtime.py`) to prepare the bundled Apple Silicon HaaS/Horizon runtime in `.local-haas-build/LocalHaas`, builds Release in `.local-build`, and copies `Autokoe.app` to `~/Downloads`.

It uses `LocalBuild.xcconfig`, `VoiceInk/VoiceInk.local.entitlements`, and the `LOCAL_BUILD` Swift flag. Without an override, it signs with automatic `Apple Development` signing and requires a valid identity; there is no automatic fallback to ad-hoc signing.

Choose an identity explicitly:

```bash
make local LOCAL_CODESIGN_IDENTITY="<SHA or name>"
```

Force ad-hoc signing:

```bash
make local LOCAL_CODESIGN_IDENTITY=-
```

Ad-hoc builds may require macOS permissions again after rebuilding.

## Packaging & Personal DMG

Build a Developer ID-signed and notarized DMG (including GPL-3.0 `LICENSE.txt`, `NOTICE.txt`, third-party notices, and `CorrespondingSource.tar.gz`):

```bash
make personal-dmg
```

To package an already-built `Autokoe.app` (after running `scripts/prepare-distribution.py`):

```bash
make package-dmg
```

For full signing, notarization, Gatekeeper verification, GPLv3 Corresponding Source checks, and GitHub Releases instructions, see [docs/DMG_RELEASE_RUNBOOK.md](docs/DMG_RELEASE_RUNBOOK.md).

## Other Commands

- `make check` — verify required tools
- `make setup` — prepare the bundled local HaaS/Horizon runtime
- `make build` — build the standard Debug configuration
- `make dev` — build and launch `Autokoe Dev.app`
- `make run` — launch `~/Downloads/Autokoe.app`, or the first app found in DerivedData
- `make package-dmg` — package an existing `Autokoe.app` into a DMG
- `make personal-dmg` — build, sign, notarize, and package a personal DMG
- `make test` — run offline Python and Swift test suites
- `make test-python` — run offline Python unit tests (Linux/macOS)
- `make clean` — remove build artifacts
- `make help` — list all commands

## Build with Xcode

```bash
make setup
open VoiceInk.xcodeproj
```

Select the `Autokoe` scheme. Run builds `Autokoe Dev.app`; Archive uses Release. `LOCAL_BUILD` applies only through `make local`.

## Troubleshooting

- Run `make check` to verify the required tools.
- Run `make setup` if `.local-haas-build/LocalHaas` is missing.
- If several Apple Development identities exist, set `LOCAL_CODESIGN_IDENTITY` explicitly.
- For additional help, open a [GitHub issue](https://github.com/RyoyaYahagi/Autokoe/issues).
