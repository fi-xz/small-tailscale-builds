# small-tailscale-builds

> **Unofficial.** These are third-party builds of [Tailscale](https://github.com/tailscale/tailscale)
> with most features compiled out. They are not produced, signed or supported by
> Tailscale Inc. Official binaries: <https://pkgs.tailscale.com/stable/>.

Small, static (`CGO_ENABLED=0`) Linux builds of `tailscaled` with the `tailscale`
CLI linked in, for routers and other devices with little flash. A GitHub Actions
workflow checks upstream once a day and, when a new stable release appears,
builds every target, smoke-tests it under qemu, and publishes a release with
checksums and build provenance.

## What is in a release

Release tags follow upstream: `v1.104.7` is upstream `v1.104.7`. If the same
upstream version is built again (profile or toolchain change), the tag gets a
suffix: `v1.104.7-r2`, `-r3`, ...

Assets, per target:

| File | Contents |
|---|---|
| `small-tailscale_<tag>_<profile>_<target>.tar.gz` | stripped binary |
| `small-tailscale_<tag>_<profile>_<target>_upx.tar.gz` | same binary, UPX-compressed (where UPX supports the target) |
| `SHA256SUMS` | sha256 of every archive |

Each archive contains:

- `tailscaled` – the combined binary
- `tailscale -> tailscaled` – symlink; the binary picks CLI or daemon mode from `argv[0]`
- `LICENSE` – Tailscale's BSD-3-Clause license
- `build-info.txt` – upstream tag and commit, Go version, GOARCH/GOARM/GOMIPS,
  profile, the full build tag list, ldflags, UPX version

### Plain or UPX?

UPX shrinks the file to roughly a quarter, which matters when it lives on a
small flash partition. The cost: at every start the UPX stub decompresses the
**entire** binary into anonymous RAM before running it. A plain binary is
mapped from the file and the kernel pages in only what is used, and can drop
those pages again under memory pressure; an unpacked UPX image is anonymous
memory, which can only be swapped out, and routers rarely have swap. So the UPX variant uses more RAM (about the size of the
plain binary, ~14 MiB) and starts slower. Pick UPX only when flash is the
tighter limit.

## Targets

All `GOOS=linux`. Sizes are for v1.104.7 with the `router` profile.

| Target | GOARCH | Extra env | tailscaled | UPX |
|---|---|---|---:|---:|
| `linux-amd64` | amd64 | | 15.1 MiB | 4.6 MiB |
| `linux-386` | 386 | | 14.3 MiB | 4.3 MiB |
| `linux-arm64` | arm64 | | 13.9 MiB | 3.7 MiB |
| `linux-armv5` | arm | `GOARM=5` | 14.4 MiB | 3.8 MiB |
| `linux-armv6` | arm | `GOARM=6` | 14.4 MiB | 3.7 MiB |
| `linux-armv7` | arm | `GOARM=7` | 14.4 MiB | 3.7 MiB |
| `linux-mips-softfloat` | mips | `GOMIPS=softfloat` | 16.3 MiB | 3.7 MiB |
| `linux-mipsle-softfloat` | mipsle | `GOMIPS=softfloat` | 16.3 MiB | 3.7 MiB |
| `linux-mips64` | mips64 | | 16.4 MiB | – |
| `linux-mips64le` | mips64le | | 16.4 MiB | – |
| `linux-riscv64` | riscv64 | | 13.3 MiB | 4.1 MiB |
| `linux-ppc64le` | ppc64le | | 14.6 MiB | 3.8 MiB |
| `linux-loong64` | loong64 | | 14.8 MiB | – |

The 32-bit MIPS builds use software floating point, so they run on cores
without an FPU (e.g. MIPS 24Kc, as in the Realtek RTL8197F). UPX does not
support mips64 or loong64.

Targets live in [`targets.json`](targets.json). `max_kib` is a size limit on
the plain binary (current size × 1.15, rounded up to a whole MiB); a build over the limit
fails, so a feature creeping in through an upstream dependency change is
noticed instead of shipped.

## Feature profile

Upstream marks every optional feature with a build tag
([`feature/featuretags`](https://github.com/tailscale/tailscale/blob/main/feature/featuretags/featuretags.go)):
`ts_omit_<name>` removes it, and `ts_include_cli` links the CLI in. The build
runs upstream's own tool

    go run ./cmd/featuretags --min --add=<profile features>

which keeps the listed features plus everything they depend on (transitively)
and emits `ts_omit_*` for all the rest. Unknown feature names fail the build.

The `router` profile ([`profiles/router.txt`](profiles/router.txt)):

| Feature | Why |
|---|---|
| `advertiseexitnode`, `useexitnode` | act as / use an exit node |
| `advertiseroutes`, `useroutes` | subnet routing, `--accept-routes` |
| `osrouter`, `iptables` | kernel TUN, routes and firewall rules (`iptables` binary, legacy or nft backend) |
| `nattraversal`, `portmapper` | direct connections: STUN, disco, NAT-PMP/PCP/UPnP |
| `bakedroots` | embedded Let's Encrypt roots for devices without a CA bundle |
| `dns` | MagicDNS and system DNS configuration (`--accept-dns`) |
| `cli` | `tailscale` command |
| `ipnbus` | lets `tailscale up` wait for login and print the auth URL; without it `up` returns at once |

Pulled in as dependencies: `c2n`, `peerapiclient`, `peerapiserver`, `udptransport`.

Not included, among others: netstack (userspace networking), SSH, Taildrop,
serve / funnel, web client, Tailnet Lock, log upload (`logtail`), health checks.

To change the feature set, edit the profile; to add another profile, add
`profiles/<name>.txt` and set `PROFILE` in the workflow.

## Build details

- Upstream tag checked out at the commit resolved when the run started; Go
  version from upstream `go.mod` (`GOTOOLCHAIN=local`).
- `CGO_ENABLED=0 go build -trimpath -ldflags "-X tailscale.com/version.longStamp=… -X tailscale.com/version.shortStamp=… -s -w -buildid=" ./cmd/tailscaled`
  – the same version stamping as upstream `build_dist.sh`.
- Archives are deterministic (sorted, mtime = upstream commit time, uid/gid 0,
  `gzip -n`); building the same inputs twice gives the same sha256.
- UPX: pinned release, `--lzma --best`, verified with `upx -t`.

### Smoke test

Every binary, plain and UPX, is checked before packaging:

- it must be static: no `INTERP` or `DYNAMIC` program header (`readelf -l`).
  A dynamic Go binary (from `-buildmode=pie` or cgo, e.g. through an
  inherited `GOFLAGS`) names a loader such as `/lib/ld-linux-aarch64.so.1`;
  on a musl device that path does not exist and exec fails with "not found".
  qemu on a glibc build host would not notice, hence the explicit check;
- under qemu-user, `tailscale version` must print the expected version and upstream commit;
- under qemu-user, `tailscaled --help` must succeed and list its flags.

qemu is pinned to a conservative CPU where it matters: `24Kc` (no FPU) for
32-bit MIPS, `arm926` for ARMv5, `arm1176` for ARMv6, `cortex-a7` for ARMv7.
This catches instructions the target CPU does not have. It does not test
networking; that needs a real device.

## Verifying a download

```sh
sha256sum -c SHA256SUMS --ignore-missing
gh attestation verify small-tailscale_v1.104.7_router_linux-arm64.tar.gz -R fi-xz/small-tailscale-builds
```

The attestation is SLSA build provenance from `actions/attest-build-provenance`:
it ties the file to this repository, the workflow file and the commit it ran
from.

## Workflow

[`.github/workflows/build.yml`](.github/workflows/build.yml), three jobs:

1. **check** (`contents: read`) – [`scripts/resolve.sh`](scripts/resolve.sh):
   newest upstream release that is not a draft or prerelease and has an even
   minor version (odd minors are upstream's unstable track). If this repo has
   no release for it, build; otherwise stop. Scheduled runs on an
   already-released version end here.
2. **build** (`contents: read`, matrix over `targets.json`) –
   [`scripts/build.sh`](scripts/build.sh): build, size check, UPX, smoke test,
   package.
3. **release** (`contents: write`, `id-token: write`, `attestations: write`) –
   `SHA256SUMS`, provenance attestation, GitHub release.

Manual run (*Actions → build → Run workflow*): leave the tag empty for the
newest stable release, or give one (`v1.104.7`). Tick *rebuild* to build a
version that was already released; the release gets the next `-rN` suffix.

All actions are pinned to commit SHAs. Workflow inputs reach scripts only
through environment variables.

GitHub disables scheduled workflows in a public repository after 60 days
without repository activity. If that happens, re-enable the workflow from the
Actions tab (or push any commit).

## Building locally

Needs bash, git, jq, Go (the version in upstream `go.mod`), and for the full
run qemu-user-static and upx.

```sh
git clone --depth 1 --branch v1.104.7 https://github.com/tailscale/tailscale upstream
scripts/build.sh linux-arm64          # -> dist/
SKIP_UPX=1 scripts/build.sh linux-mips-softfloat
```

Environment: `SRC` (upstream checkout, default `./upstream`), `OUT`
(default `./dist`), `PROFILE` (default `router`), `UPX_BIN`, `QEMU_DIR`
(directory holding `qemu-<arch>-static`), `SKIP_UPX=1`. Note that the upx path
goes in `UPX_BIN`, not `UPX`: upx reads `$UPX` as extra command-line options.

## License

- The build scripts, workflow and profiles in this repository: MIT, see
  [`LICENSE`](LICENSE).
- The distributed binaries are Tailscale, under Tailscale's BSD-3-Clause
  license, which is included in every archive. This repository's MIT license
  does not apply to them.
