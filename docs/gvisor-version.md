# The gVisor release pin

agentmoat installs a specific gVisor release onto the nodes it builds. This
page explains where that pin lives, why it is a pin and not `latest`, how it
is kept current, and how to bump it by hand.

## Where the pin lives

The same `yyyymmdd.N` tag appears in three load-bearing files:

| File | Field |
| --- | --- |
| `packer/eks-gvisor-al2023.pkr.hcl` | `variable "gvisor_version" { default = ... }` |
| `kind/Dockerfile.gvisor-node` | `ARG GVISOR_VERSION=...` |
| `scripts/build-gvisor-node.sh` | `GVISOR_VERSION="${GVISOR_VERSION:-...}"` |

The current pin is `20261123.2`. `make check-gvisor-version` fails when the
three disagree.

gVisor tags look like `release-20261123.2` on GitHub and in `runsc --version`.
The download URLs drop the `release-` prefix, so the pin is written without it.

## Why a pin, and not the apt repository or `latest`

gVisor's install guide recommends its Debian package where possible. Neither
node image can use it:

- The EKS AMI is Amazon Linux 2023, which uses `dnf` and RPM. gVisor publishes
  no RPM.
- The kind node image is Debian-based, but it is a Docker build that must be
  reproducible. Pulling `latest` at build time would make two builds of the
  same commit install different binaries.

Both images therefore download the release tarball `gvisor.tar.bz2` and its
`gvisor.tar.bz2.sha512` from
`https://storage.googleapis.com/gvisor/releases/release/<tag>/<arch>/` and
verify the checksum. A pin plus automation to keep it fresh gives
reproducibility and currency at the same time.

## What the release tarball holds

From release `20260831.0` on, gVisor publishes one tarball per architecture
(`gvisor.tar.bz2` and `gvisor.tar.zstd`, each with a `.sha512`). It no longer
publishes `runsc` and `containerd-shim-runsc-v1` as separate files. The
tarball holds:

| Path | Installed as |
| --- | --- |
| `runsc` | `/usr/local/bin/runsc` |
| `containerd-shim-runsc-v1` | `/usr/local/bin/containerd-shim-runsc-v1` |
| `gvisor-bin/` (`gvisor_sentry`, `checkpointgofer`, `runsc-fd-parking`, ...) | `/usr/local/bin/gvisor-bin/` |

`gvisor-bin/` holds runsc's *sidecar* binaries. runsc looks for the directory
next to its own binary. Older releases fell back to copies embedded in
`runsc` when the directory was missing. From `20260831.0` the default
`--sidecar-usage-policy` refuses that fallback, so an install without
`gvisor-bin/` cannot start a sandbox. Both images install it.

From `20261019.0`, `runsc` also gives some of its own subcommands to
`gvisor_sentry`, and `runsc nvproxy` is one of them. A `runsc` binary without
`gvisor-bin/` next to it can then print its version but not the nvproxy
driver list. `agentmoat probe nvproxy` mounts `gvisor-bin/` as well as
`runsc` on such a node (see
[`gpu-nvproxy.md`](gpu-nvproxy.md#when-the-probe-runs-a-second-pod)).

From `20261116.0`, runsc confines each sandbox to a device cgroup
(gVisor commit "Confine the sandbox to a device cgroup", PR 16485). Before
it, the sandbox's cgroup allowed every host device (`a *:* rwm`), so a
process that took over the Sentry or the Gofer could open any device node
it could reach. Now the host kernel enforces an allowlist: `/dev/null`,
`/dev/ptmx` and the pseudo-terminals, overlayfs whiteouts,
`/dev/cpu_dma_latency`, the platform's device (`/dev/kvm` on the KVM
platform, none on systrap), the devices in the container's OCI spec (which
is where a Kubernetes device plugin puts a GPU), and the NVIDIA driver
majors when the NVIDIA hook is in use. cgroup v1 uses the `devices`
controller and fails sandbox creation when that controller is not mounted;
cgroup v2 attaches a `BPF_PROG_TYPE_CGROUP_DEVICE` program and needs Linux
5.6 or newer. The EKS AMI (Amazon Linux 2023) runs cgroup v2 on a 6.x
kernel. A kind node uses whatever cgroup version its host runs. Both images
use the systrap platform, which has no device to allow.

What runs inside the sandbox does not change: `/dev/zero`, `/dev/fuse` and
the other devices a pod sees are the Sentry's own. Checked against runsc
`20261102.0` and `20261116.0` side by side under Docker on a cgroup v1
host: a declared `/dev/fuse` opens on both, a bind-mounted host `/dev/kmsg`
fails to read on both (the device is not passed through), and only
`20261116.0` refuses a host process in the sandbox's cgroup a device off
the list. `scripts/check-device-cgroup.sh` (`make check-device-cgroup`)
checks the confinement on a node, and `make e2e` runs it on the kind worker.

From `20261123.1`, runsc's `--oci-seccomp` flag defaults to true
(`runsc/config/flags.go`; it is false at `20261123.0`). runsc now loads the
container's OCI seccomp filter inside the sandbox, and the Sentry applies it
to the application's syscalls. Before, runsc skipped the filter unless the
flag was set and logged "Seccomp spec is being ignored because oci-seccomp
is disabled", so a pod with `seccompProfile: RuntimeDefault` ran with no
filter. This adds a layer, and it can break a workload that makes a call its
profile does not allow: containerd's default profile allows `unshare`,
`mount` and `bpf` only with `CAP_SYS_ADMIN`. Checked against runsc
`20261123.1` with containerd's default profile: the filter is installed
(`Seccomp: 2` in `/proc/self/status`) and `unshare -U` fails with `EPERM`;
with `--oci-seccomp=false` the same pod has no filter and `unshare` works.
`agentmoat probe seccomp` reports what each workload's profile refuses
before the move, and `make check-oci-seccomp` checks the enforcement on a
node group (see [`preflight.md`](preflight.md#seccomp-probe)). Both images
also register a second containerd handler, `gvisor-seccomp-audit`, for the
probe's trials.

The kind image extracts the tarball in a separate build stage, because
`kindest/node` has no `bzip2`. The Packer template installs `bzip2` with
`dnf` only when the base AMI lacks it.

Releases up to `20260817.0` publish the tarball as well as the separate
files, so the checker works for pins on either side of the change.

## How the pin is kept current

Two workflows share `scripts/check-gvisor-version.sh`:

- **CI on every PR** (`.github/workflows/ci.yml`, job `gvisor-pin`) checks that
  the three pins agree and that the tarball and its checksum exist for both
  architectures. It does not fail on drift, so a PR never turns red because
  gVisor shipped that morning.
- **Weekly drift check** (`.github/workflows/gvisor-drift.yml`, Mondays 06:17
  UTC, also on manual dispatch) runs the checker with `--latest`. That mode
  asks the GitHub tags API for the newest release whose tarball is in the
  bucket. A tag can exist before its artifacts are uploaded, and some tags
  never get any (`20260824.0` has none), so "latest" means "newest
  published", not "newest tagged". When the pin is behind, the run opens an
  issue with the label `gvisor-drift`, assigned to the repository owner. The
  issue names the new tag and gives the bump commands. See
  [Bumping by hand](#bumping-by-hand).

Every tag the checker skips prints a warning, which shows as an annotation on
the workflow run. It used to be a quiet note, and that hid a real failure: when
gVisor stopped publishing the separate `runsc` files, the checker read each
new release as "not uploaded yet" and skipped `20260824.0` through
`20260914.0`. The drift runs of 2026-09-07, -14 and -21 stayed green while the
pin fell four releases behind. A skip that repeats on the same tag for more
than a week means the bucket layout changed again. Check
`gsutil ls gs://gvisor/releases/release/<tag>/<arch>/` (or the
[bucket listing API](https://storage.googleapis.com/storage/v1/b/gvisor/o?prefix=releases/release/))
and update `GV_ARTIFACTS` in `scripts/lib/gvisor-version.sh`, the
Dockerfile and the Packer template together.

There is at most one open drift issue. Each weekly run does one of these:

| Pin | Open drift issue | What the run does | Run result |
| --- | --- | --- | --- |
| behind | none | Opens one. | green |
| behind | yes, names an older release | Updates the title and body, and comments. | green |
| behind | yes, names the same release | Nothing. | green |
| current | yes | Closes it. | green |
| current | none | Nothing. | green |
| real error | any | Nothing. | red |

A real error is a network error, pins that disagree, or a missing tarball for
the current pin. So a red run always means the check itself needs a look.
GitHub sends the failure email for a scheduled run to the person who last
changed the `cron` line of the workflow, if that person has Actions
notifications turned on.

Until 2026-10 the run failed on drift. gVisor ships most weeks, so the run was
red most Mondays, and the red run of 2026-10-19 was read as a broken check.
An issue stays open until the pin catches up, and a red run keeps one meaning.

The drift workflow does not open the bump PR. An earlier version did, and that
needed a repository setting that lets GitHub Actions create and approve pull
requests (which also lets any workflow approve a PR toward the review rule on
`main`), or a personal access token. It also saved little work: a bump must
pass `make e2e` on a local kind cluster before it merges, so a person runs the
bump locally anyway. The issue needs only the `issues: write` permission, no
repository setting, and no secret.

Dependabot (`.github/dependabot.yml`) covers GitHub Actions and Go modules.
It cannot see this pin, which is why the drift workflow exists.

## Bumping by hand

```bash
# Am I behind? Exit 2 means yes; the output names the newest published tag.
make check-gvisor-latest

# Rewrite the pin and re-run the checks.
./scripts/bump-gvisor-version.sh 2026MMDD.N

# The kind image is cached by tag. The build script rebuilds when the baked
# gVisor version differs, but an existing cluster keeps its old node image.
make kind-down && make e2e

# Rebuild and roll the EKS AMI when you are ready (see docs/eks-deployment.md).
```

In this page, the script rewrites only the "current pin" and "tags look
like" lines, so the history above keeps the tags it names. Every other
mention of the old tag in the tree is reported as a warning. If the mention
is a pin, add its file to the script's `FILES` list. History and test
fixtures that name the tag on purpose can stay as they are.

## The minimum release in the preflight

The pin is what agentmoat installs. `MinRunsc` in `pkg/preflight/runsc.go` is
the oldest release the preflight accepts on a node without the
`runsc-below-minimum` warning (see [`preflight.md`](preflight.md)). It is
`20261123.0`, the first release where `/proc/[pid]/fdinfo` needs ptrace read
access (gVisor PR 17107) and the Sentry chroot keeps `nosuid`, `nodev` and
`noexec` on its root mount (gVisor PR 17743).

The minimum stays at `20261123.0` while the pin is `20261123.2`. The fixes
behind it are in all three releases. What `20261123.1` adds is a change of
behavior, not a fix: runsc loads the container's OCI seccomp filter by
default, which can refuse syscalls a workload makes. The seccomp probe covers
that release on its own (`seccomp-runsc-before-default`), so raising the
minimum to it would warn nodes on `20261123.0` into an upgrade that wants a
trial first.

The pin skips `20261123.1`. With containerd 2.x, that release's shim runs
every container of a pod in one shim, and mounting the rootfs of a
many-layer image can end the OS thread that started the pod's `runsc wait`;
the parent-death signal then kills it, the sandbox stops, and the next
container fails with "cannot start container ... in state stopped" (gVisor
issue 18019). `20261123.2` carries only the fix (gVisor PR 18033, cherry-picked
as PR 18055): the shim starts such commands on a thread that stays until the
command exits.

The bump script does not move it. Raise it by hand, and only for a fix that
matters to agentmoat users: a newer minimum warns on every node that has not
been rebuilt. `TestPinnedReleaseMeetsMinRunsc` fails when the pin is older
than the minimum, so the node agentmoat builds always passes its own
preflight.

Two things the script cannot bump for you, both in the release notes of the
new tag:

- the NVIDIA card list nvproxy supports (`NvproxySupportedProducts` in
  `pkg/preflight/gpu.go`; see [`gpu-nvproxy.md`](gpu-nvproxy.md));
- the supported driver list, which is compiled into `runsc` and which
  `agentmoat probe nvproxy` reads from the nodes, so it needs no code change
  but does need the nodes re-imaged before the probe reports the new list.

`make e2e` runs the nvproxy probe against the new `runsc`, so do not skip it
for a bump that looks routine. The bump from `20261012.0` to `20261102.0`
passed every other e2e step and failed that one: `20261019.0` had moved
`runsc nvproxy` into the `gvisor_sentry` sidecar, and the probe pod mounted
only the `runsc` file.
