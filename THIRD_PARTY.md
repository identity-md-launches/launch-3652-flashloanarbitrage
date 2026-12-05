# Included third-party files

No package installation or network access is necessary to build/test the delivered project.

| Files | Version / provenance | License |
|---|---|---|
| `lib/forge-std/src/` | foundry-rs/forge-std tag `v1.9.7`, source directory from the tagged GitHub archive | MIT / Apache-2.0; both notices included in `lib/forge-std/` |
| `engine/vendor/ethers.js` | ethers npm `6.13.5`, standalone ES-module distribution (`dist/ethers.min.js`) | MIT, `engine/vendor/ethers.LICENSE.md` |

Ethers distribution SHA-256: `08f3be0965c8cefc3225e840f84de0fb50aaa0564bd9867d78e3017207b432ae`.
Ethers license SHA-256: `a90ff8eedc2c3b456d6594d60aa287ba30ea911b3e0f1c4bb359a9c8f3f2e37e`.

Protocol interfaces in `src/interfaces/Protocols.sol` are minimal ABI declarations for the calls this executor makes. No external runtime library linking is required. No upstream implementation of lending, swaps, pricing or private transaction submission is silently bundled as an application contract.
