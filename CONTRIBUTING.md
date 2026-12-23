# Contributing to Forgejo Actions Orchestrator

## Develop

```sh
cargo test
cargo clippy --all-targets -- -D warnings
cargo fmt --check
```

Optional [lefthook](https://github.com/evilmartians/lefthook) hooks run rustfmt, clippy, tests and `shellcheck` before each commit. rustfmt fixes staged files instead of failing the commit.

```sh
lefthook install
```

### Run locally

```sh
FORGEJO_RUNNER_TOKEN=… FORGEJO_STATUS_TOKEN=… HETZNER_TOKEN=… cargo run -- --config config.toml
```

### Provider prices

`scripts/pricing.py` regenerates the price list at the end of `config.example.toml`. It needs `HETZNER_TOKEN`, `GCORE_TOKEN` and `GCORE_PROJECT_ID`. Vultr, Cherry Servers and Scaleway prices need no credentials.

```sh
python3 scripts/pricing.py           # print
python3 scripts/pricing.py --write   # rewrite config.example.toml
```

## Releases

`deploy/build.sh` builds a static `x86_64-unknown-linux-musl` binary, the same byte for byte on Linux x86_64 and macOS arm64. It needs [rustup](https://rustup.rs), curl, xz and a C compiler, and downloads the pinned zig and cargo-zigbuild into `~/.cache/forgejo-actions-orchestrator`.

### Verify a release

```sh
git checkout <tag>
git verify-tag <tag>
./deploy/build.sh
```

The printed SHA-256 must match the one in the release's `SHA256SUMS.asc`. Releases after v1.3.0 are also attested by GitHub:

```sh
gh attestation verify forgejo-actions-orchestrator-linux-x86_64 --repo VityaSchel/forgejo-actions-orchestrator
```

### Publish a release

1. Push the signed tag. [release.yml](./.forgejo/workflows/release.yml) builds it at Hetzner and [reproduce.yml](./.github/workflows/reproduce.yml) on GitHub.
2. Run `deploy/release.sh <tag>`. It builds the tag again and signs the checksums only if all three builds match. It needs `gh`, `jq` and the release key.
3. Publish the release with the binary, `SHA256SUMS.asc` and the notes it wrote. GitHub then compares the published files with its own build and attests them.
