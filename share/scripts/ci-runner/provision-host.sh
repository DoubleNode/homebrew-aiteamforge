#!/usr/bin/env bash
# provision-host.sh — Provision the self-hosted GitHub Actions runners on a CI
# host (XACA-1385-003/-004/-005; generalized from provision-m1mini.sh by
# XACA-1436-001 so a second host such as M4Mini can reuse it).
#
# Run ON the host, once, under sudo, AFTER create-ci-runner-user.sh:
#   sudo bash provision-host.sh --host <name> --token-file <path-to-token>
#
# M1Mini keeps its exact historical configuration in the thin wrapper
# provision-m1mini.sh (same runner names, labels, VM, daemons as before).
#
# Host-shaped knobs (everything else is identical per host):
#   --host <name>        REQUIRED. Runner names <host>-linux-N / <host>-macos-1,
#                        the runner label <host>, reporter machine name, and the
#                        default VM + daemon names (so hosts never collide).
#   --linux-count <N>    Linux runners in the VM (default 2).
#   --vm-cpus <N> / --vm-memory <GiB>   VM size (default 4 / 6; disk fixed 60GiB).
#   --no-macos           Linux side only: no macOS runner, no macOS daemon.
#   --no-linux           macOS side only (XACA-1461): no Lima, no VM, no guest stages,
#                        no lima-vm daemon, no guest JIT scripts. The ci-runner user,
#                        macOS runner + daemon, pool agent and reporter stay. Combining
#                        it with --no-macos leaves nothing to provision: usage error (rc 2).
#   --label <extra>      Extra runner label, repeatable (default: none).
#   --legacy-names       Keep the pre-XACA-1436 unsuffixed VM/daemon names
#                        (ci-linux, com.doublenode.ci-runner.*). Only for
#                        romulus/m1mini (the M1Mini wrapper), whose live artifacts
#                        carry those names; --host romulus implies it (XACA-1937).
#   --no-register        Register NO GitHub runner (XACA-1442): VM + guest
#                        baseline + runner tarball cache + reporter daemon only;
#                        no token needed, no persistent runner, no macOS runner
#                        daemon. Under the JIT model runners are minted per job.
#                        Mutually exclusive with --token-file. Consumed by
#                        XACA-1443 (`aiteamforge ci enable`).
#   --with-agent         Also install the Fleet CI Pool agent (see "AGENT").
#                        Opt-in; without it nothing agent-related happens.
#   --agent-key-file <p> The per-host dispatch key (fcp_...); needs --with-agent.
#   --server-url <url>   Fleet Monitor base URL for the agent; needs --with-agent.
#   --jit-slots <N>      agent linuxSlots, independent of --linux-count; needs --with-agent.
#   --telemetry-key-file <p>  The per-host CI telemetry key (fct_ + 43 chars; XACA-1422)
#                        the reporter pushes with. Refused unless it has that exact shape,
#                        so the fleet-wide token can never be placed. Without it a
#                        re-provision keeps an existing fct_ key and otherwise leaves the
#                        reporter with NO key (WARN). Mint one with
#                        POST /api/ci-pool/machines/<host>/telemetry-key (runbook 11).
#
# Other modes:
#   --dry-run   print what WOULD happen (with current state where it can be
#               read); changes nothing, needs no root.
#   --status    read-only health report; exit 0 = everything up, 1 = something
#               down, 2 = macOS side up but Linux side NOT checked (no sudo).
#
# Idempotent: every step checks state first. A re-run converges, never
# re-registers an existing runner (skips when `.runner` exists), and never
# needs a token unless a runner is actually missing.
#
# ── WHAT IT BUILDS ─────────────────────────────────────────────────────────
#   Lima vz VM `ci-linux-<host>` (default 4 CPU / 6 GiB / 60 GiB; `ci-linux`
#   under --legacy-names), owned by `ci-runner`
#     * NO host mounts (--mount-none, verified in the guest). A Lima default
#       mount would expose /Users/ci-runner — where the macOS runner's
#       credentials live — to every job that runs in the guest.
#     * no containerd/nerdctl (the workflows use no services:/container:)
#     * guest user `runner` + passwordless sudo (workflows `sudo apt-get`;
#       the VM, not sudo, is the isolation boundary)
#     * --linux-count runners: /opt/actions-runner-{1..N}, systemd services
#   LaunchDaemon com.doublenode.ci-runner.<host>.lima-vm   starts the VM at boot
#   macOS runner  ~ci-runner/actions-runner-macos          (unless --no-macos)
#   LaunchDaemon com.doublenode.ci-runner.<host>.macos     keeps it running
#   LaunchDaemon com.doublenode.ci-runner.<host>.reporter  telemetry push every
#                60 s (XACA-1387-004; see "REPORTER" below)
#   LaunchDaemon com.doublenode.ci-runner.<host>.recycle   (XACA-1708-005) every 1 h runs
#                `ci-host.sh recycle --host <host> --if-idle --min-uptime 86400 --pressure-min-uptime 3600`
#                as root: restarts the idle Lima VM so host RAM/swap it never gives back is reclaimed
#                (after 24 h, or after 1 h while the host is under memory pressure, XACA-2079). Skipped
#                under --no-linux; --no-recycle-schedule removes it; --refresh-recycle-only re-stages
#                only it after an upgrade. See "RECYCLE SCHEDULE" below.
#   (.<host> is omitted from the daemon labels under --legacy-names.)
#
# Daemons (System domain, UserName=ci-runner) rather than LaunchAgents: an
# agent needs a GUI login session; a daemon runs at boot with nobody logged
# in. Proven in the XACA-1385-002 spike (vz VM boots under a daemon).
#
# ── REPORTER (XACA-1387-004) ───────────────────────────────────────────────
# fleet-monitor/client/ci-runner-reporter.sh is copied to ${REPORTER_DEST}
# (root-owned) and run by a System LaunchDaemon as ci-runner every 60 s, the
# same domain/user as the runners, because only ci-runner can see the Lima VM.
# Server URL + telemetry key: the reporter reads
# $HOME/.aiteamforge/fleet-config.json (centralServer.apiEndpoint/authToken).
# This script places a MINIMAL file at ~ci-runner/.aiteamforge/fleet-config.json,
# mode 600, and the FLEET-WIDE token is never copied into it (XACA-1422):
#   * apiEndpoint  copied from the invoking sudo user's fleet-config (or
#                  --fleet-config <path>), else kept from the existing file.
#   * authToken    the per-host fct_ key from --telemetry-key-file; without the
#                  flag, the existing authToken is kept ONLY if it already is an
#                  fct_ key. Anything else is REMOVED (WARN), so every run leaves
#                  no fleet token on the host. The source file's authToken is
#                  never read. A host with no key cannot report until re-run
#                  with --telemetry-key-file.
# The key is never in the plist or any argv (python reads the file). Missing
# source config = WARN, not abort: telemetry must not block provisioning.
#
# ── TOKEN HANDLING ─────────────────────────────────────────────────────────
# The one registration token (1 h, single purpose) registers every
# runner. It is read from --token-file and travels only on stdin (host
# redirect -> sudo -> limactl -> ssh -> guest) and into config.sh through
# the ACTIONS_RUNNER_INPUT_TOKEN environment variable, so it is never in any
# argv (`ps`), never written to disk by this script, never logged. The host
# token file is deleted on exit, success OR failure (trap).
#
# ── AGENT (XACA-1442) ──────────────────────────────────────────────────────
# Opt-in (--with-agent). Dormant otherwise: without the flag the behaviour and
# the --dry-run output are byte-identical to before the agent existed.
# fleet-monitor/client/ci-pool-agent.py is installed to ${AGENT_DEST} and run by
# a System LaunchDaemon (com.doublenode.ci-runner.<host>.agent) WITHOUT UserName,
# i.e. as ROOT: every macOS job runs as ci-runner, so an agent running as
# ci-runner would let a job read the dispatch key (plan D2).
#   * key:    --agent-key-file is read through a stdin redirect into
#             `install -m 600 -o root -g wheel /dev/stdin ${AGENT_KEY}`, so it is
#             never in any argv. Anything not starting `fcp_` is refused (rc 2)
#             BEFORE anything is written, so the fleet-wide token cannot be
#             placed by mistake. The source file is deleted on exit (trap), like
#             --token-file; a REFUSED file is left alone. Never in the plist.
#   * config: ${AGENT_CFG} {serverUrl,machine,vmName,linuxSlots,macSlots},
#             root:wheel 0644, no secrets. The key is re-read each poll, so
#             rotation = re-run with a new --agent-key-file, no restart.
#   * stages: stage_guest_jit (guest ci-runner-jit.sh + job-started hook),
#             stage_mac_jit (macOS slot script + hook), stage_agent (script,
#             config, key, plist, daemon). XACA-1443 reuses these.
#
# Bash 3.2 compatible (macOS /bin/bash): no associative arrays, no ${x,,}.

set -euo pipefail

# ── Constants ─────────────────────────────────────────────────────────────
# Root-owned locations. Each can be redirected with the SAME env names teardown-host.sh uses (XACA-1443-015),
# so the idempotency / manifest tests can run this script for real in a sandbox. A sudo'd script does not
# inherit the caller's environment (env_reset), so these are not an injection route; unset = the real paths.
CI_USER="${CI_RUNNER_USER:-ci-runner}"
CI_GROUP="ci-runner"
CI_HOME="${CI_RUNNER_HOME:-/Users/${CI_USER}}"
CI_PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
LIMACTL="${CI_LIMACTL_PATH:-/opt/homebrew/bin/limactl}"
LD_DIR="${CI_LAUNCHDAEMONS_DIR:-/Library/LaunchDaemons}"
LIBEXEC_DIR="${CI_LIBEXEC_DIR:-/usr/local/libexec}"
MANIFEST_DIR="${CIH_STATE_DIR:-/usr/local/etc/ci-runner}"   # XACA-1440 pause markers live here too

# Host-shaped values: set from flags, names derived in derive_names() after
# parsing. Defaults reproduce the M1Mini shape.
HOST=""
LEGACY_NAMES=0
NO_MACOS=0
NO_LINUX=0
EXTRA_LABELS=""        # comma-joined --label values
VM_NAME=""             # derived unless --vm-name
VM_CPUS=4
VM_MEMORY_GIB=6
VM_MEMORY=""           # derived: <GiB>GiB
VM_DISK="60GiB"

REPO_URL="https://github.com/DoubleNode/dev-team"
RUNNER_LABELS=""         # derived: <host>[,extra]; config.sh itself adds self-hosted, <OS>, <ARCH>
# XACA-1443-014: the actions/runner version is resolved by lib/ci-runner-version.sh (GitHub latest + its published
# sha256, else the runner already staged, else the PINNED fallback in runner-pin.conf; never an unverified download).
# The old hard-coded RUNNER_VERSION_FALLBACK is gone: the pin is data that ships with each release.
RUNNER_SHA_LINUX=""; RUNNER_SHA_OSX=""; RUNNER_SOURCE=""; RUNNER_CHECKED_AT=""

LINUX_RUNNER_COUNT=2
MAC_RUNNER_NAME=""       # derived: <host>-macos-1
MAC_RUNNER_DIR="${CI_HOME}/actions-runner-macos"

LOG_DIR="${CI_HOME}/Library/Logs/ci-runner"
LABEL_VM=""              # derived (see derive_names)
LABEL_MAC=""
PLIST_VM=""
PLIST_MAC=""

GUEST_SCRIPT="/usr/local/sbin/ci-runner-install.sh"

# Reporter (XACA-1387-004)
LABEL_REPORTER=""        # derived
PLIST_REPORTER=""
REPORTER_DEST="${LIBEXEC_DIR}/ci-runner-reporter.sh"
REPORTER_MACHINE=""      # derived: <host>
REPORTER_INTERVAL=60

# Recycle schedule (XACA-1708-005). Default ON for any host with a Linux lane.
RECYCLE_SCHEDULE=1
RECYCLE_EVERY_HOURS=1          # --recycle-every-hours N  -> StartInterval N*3600 (XACA-2079: was 6)
RECYCLE_MIN_UPTIME_HOURS=24    # --recycle-min-uptime-hours N -> ci-host.sh --min-uptime N*3600
RECYCLE_PRESSURE_MIN_UPTIME_HOURS=1  # --recycle-pressure-min-uptime-hours N -> ci-host.sh --pressure-min-uptime N*3600 (XACA-2079)
REFRESH_RECYCLE_ONLY=0         # --refresh-recycle-only: re-stage the recycle runtime + daemon, nothing else (XACA-2079)
LABEL_RECYCLE=""               # derived
PLIST_RECYCLE=""
# Root-owned runtime copy of ci-host.sh + its lib + provision-host.sh (ci-host derives the host's names by
# sourcing ../provision-host.sh relative to lib/). A root daemon must never execute a user-writable checkout.
RECYCLE_RUNTIME_DIR="${LIBEXEC_DIR}/ci-host"
REPORTER_CFG_DIR="${CI_HOME}/.aiteamforge"
REPORTER_CFG="${REPORTER_CFG_DIR}/fleet-config.json"
# XACA-1443-016: the client payload is chosen by PROVENANCE, never by "does some directory exist".
#   1. a sibling client/ dir beside this script: only the SHIPPED bundle ($AITEAMFORGE_DIR/scripts/ci-runner/,
#      placed by the tap installer) has one, and it wins unconditionally.
#   2. else the dev-team tree's fleet-monitor/client, but ONLY when this script sits in a checkout carrying the
#      .aiteamforge-source-tree sentinel at its root. A customer install also has
#      $AITEAMFORGE_DIR/fleet-monitor/client (holding only fleet-reporter.sh, or stale same-named files), which
#      the old "-d ../../fleet-monitor/client" test mistook for the payload and then installed as root.
#   3. else the sibling path anyway: it does not exist, so the preflight below refuses BEFORE any side effect.
_PH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
_PH_ROOT="$(cd "${_PH_DIR}/../.." 2>/dev/null && pwd)"
if [ -d "${_PH_DIR}/client" ]; then
  _PH_CLIENT="${_PH_DIR}/client"
elif [ -f "${_PH_ROOT}/.aiteamforge-source-tree" ] && [ -d "${_PH_ROOT}/fleet-monitor/client" ]; then
  _PH_CLIENT="${_PH_ROOT}/fleet-monitor/client"
else
  _PH_CLIENT="${_PH_DIR}/client"
fi
REPORTER_SRC="${_PH_CLIENT}/ci-runner-reporter.sh"
FLEET_CONFIG_SRC="${FLEET_CONFIG_SRC:-}"   # --fleet-config / env; default resolved from $SUDO_USER

# Fleet CI Pool agent (XACA-1442). Only used under --with-agent.
WITH_AGENT=0
JIT_SLOTS=""             # XACA-1445-029: --jit-slots N; empty = agent.json linuxSlots follows --linux-count
NO_REGISTER=0
SEND_PAUSE_MARKER=1       # XACA-1457: agent.json sendPauseMarker; --no-pause-marker sets 0
REFUSE_IF_BUSY=0         # XACA-1443-015: `ci refresh` re-provisions an ENABLED host; refuse (rc 3) while a pool job runs
AGENT_KEY_FILE=""
TELEMETRY_KEY_FILE=""    # XACA-1422: per-host fct_ key for the reporter
SERVER_URL=""
LABEL_AGENT=""           # derived
PLIST_AGENT=""
AGENT_DEST="${LIBEXEC_DIR}/ci-pool-agent.py"
AGENT_CFG_DIR="${CI_AGENT_CFG_DIR:-/usr/local/etc/ci-pool-agent}"
AGENT_CFG="${AGENT_CFG_DIR}/agent.json"
AGENT_KEY="${AGENT_CFG_DIR}/agent.key"
AGENT_STATE_DIR="${CI_AGENT_STATE_DIR:-/usr/local/var/ci-pool-agent}"
AGENT_LOG_DIR="${CI_AGENT_LOG_DIR:-/Library/Logs/ci-pool-agent}"
# Root-owned (NOT ci-runner's log dir: a ci-runner-owned dir would let a job plant a symlink that root then opens).
# Default is a sibling of the agent log dir, so every env redirect of CI_AGENT_LOG_DIR also sandboxes it.
RECYCLE_LOG_DIR="${CI_RECYCLE_LOG_DIR:-$(dirname "$AGENT_LOG_DIR")/ci-runner}"
AGENT_SRC="${_PH_CLIENT}/ci-pool-agent.py"
GUEST_JIT_SRC="${_PH_CLIENT}/ci-runner-jit-guest.sh"
MAC_JIT_SRC="${_PH_CLIENT}/ci-runner-jit-macos.sh"
JOB_STARTED_SRC="${_PH_CLIENT}/ci-runner-job-started.sh"
GUEST_JIT_DEST="/usr/local/sbin/ci-runner-jit.sh"
GUEST_JOB_STARTED_DEST="/usr/local/sbin/ci-runner-job-started.sh"
# XACA-1537-003: workspace git-pack consolidation hook for the PERSISTENT Linux runners. REQUIRED payload on a Linux
# run (XACA-1568-004): the bundle ships it, so a missing source is FAIL CLOSED (stage_guest_workspace_gc dies; --dry-run
# reports it as a blocking problem), never warned about and skipped. --no-linux needs no hook and skips it.
GC_SRC="${_PH_CLIENT}/ci-runner-workspace-gc.sh"
GUEST_GC_DEST="/usr/local/sbin/ci-runner-workspace-gc.sh"
MAC_JIT_DEST="${LIBEXEC_DIR}/ci-runner-jit-macos.sh"
MAC_JOB_STARTED_DEST="${LIBEXEC_DIR}/ci-runner-job-started.sh"

# ── Args ──────────────────────────────────────────────────────────────────
MODE="provision"      # provision | dry-run | status | baseline-only  (--refresh-recycle-only narrows provision/dry-run)
TOKEN_FILE=""
VM_NAME_OVERRIDE=""

usage() {
  cat <<'EOF'
Usage:
  sudo bash provision-host.sh --host <name> --token-file <path>   provision / register missing runners
  sudo bash provision-host.sh --host <name>                       converge only (all runners registered)
  ... [--fleet-config <path>]   fleet-config.json the reporter's apiEndpoint is copied from
                                (default: ~$SUDO_USER/.aiteamforge/fleet-config.json);
                                its authToken (the fleet token) is NEVER copied
  ... [--telemetry-key-file <p>] per-host telemetry key file (one line: fct_ + 43 chars of
                                [A-Za-z0-9_-]); becomes the reporter's authToken, then the
                                file is deleted. Without it an existing fct_ key is kept and
                                anything else is removed (the reporter then cannot report)
       bash provision-host.sh --host <name> --dry-run [--token-file <path>]
       bash provision-host.sh --host <name> --status              (sudo for full detail)

Host shape (all optional except --host):
  --host <name>        host name: runner names <name>-linux-N / <name>-macos-1, label <name>
  --linux-count <N>    PERSISTENT Linux runners in the VM (default 2)
  --vm-cpus <N>        VM CPUs (default 4)
  --vm-memory <GiB>    VM memory in GiB (default 6)
  --vm-name <name>     override the derived VM name (ci-linux-<host>)
  --no-macos           skip the macOS runner (and its daemon) entirely
  --no-linux           skip the Lima VM, the guest and its runners entirely (macOS side only);
                       not combinable with --no-macos or --baseline-only
  --label <extra>      extra runner label, repeatable
  --legacy-names       unsuffixed VM/daemon names (romulus/m1mini only; implied by --host romulus)
  --no-register        register no GitHub runner (VM + baseline + cache + reporter only);
                       no token needed; not combinable with --token-file
  --refuse-if-busy     exit 3, changing nothing, while the agent's slots.json shows a pool job
                       starting/busy/cleaning (or cannot be read). `aiteamforge ci refresh` passes it.

Fleet CI Pool agent (XACA-1442, opt-in; nothing is installed without --with-agent):
  --with-agent         install the agent daemon (runs as root) + JIT scripts
  --agent-key-file <p> per-host dispatch key file (must start fcp_); needs --with-agent
  --server-url <url>   Fleet Monitor base URL (https://...); needs --with-agent
  --jit-slots <N>      agent linuxSlots (JIT Linux slots, N >= 0), independent of --linux-count
                       (which sets PERSISTENT runners); default = --linux-count; needs --with-agent;
                       with --no-linux only 0 is allowed
                       (default: origin of the invoking user's centralServer.apiEndpoint)
  --no-pause-marker    agent.json gets "sendPauseMarker": false (default true): the agent stops sending
                       its XACA-1440 pause marker; for hosts polling an older server that rejects it.

Recycle schedule (XACA-1708-005; default ON when the host has a Linux lane):
  --no-recycle-schedule          install no recycle daemon, and REMOVE one a previous provision installed
  --recycle-every-hours <N>      run interval, hours (default 1; a tick that recycles nothing is a cheap NOOP)
  --recycle-min-uptime-hours <N> only recycle a VM up at least this long (default 24)
  --recycle-pressure-min-uptime-hours <N>
                                 ...or this long while the host is under memory pressure (default 1;
                                 must not exceed --recycle-min-uptime-hours) (XACA-2079)
  --refresh-recycle-only         re-stage ONLY the recycle runtime copy (ci-host.sh + lib) and its daemon
                                 on an already-provisioned host (e.g. after `brew upgrade`); nothing else
                                 is touched. Combine with --dry-run to preview. Run with the SAME --host
                                 (and --legacy-names) the host was provisioned with; refused otherwise.

Development aid (runs as the CURRENT user, no daemons, no registration):
       bash provision-host.sh --host <name> --baseline-only --vm-name <vm>
EOF
}

# Positive-integer flag value or a usage error.
need_uint() { # flag value
  case "$2" in ''|*[!0-9]*) echo "provision-host.sh: $1 needs a positive integer, got '$2'" >&2; usage >&2; exit 2 ;; esac
  [ "$2" -ge 1 ] || { echo "provision-host.sh: $1 must be >= 1" >&2; usage >&2; exit 2; }
}

# Name-shaped flag value (VM name, runner label): letters, digits, '.', '_', '-',
# starting alphanumeric. Rejects empty, spaces, commas (labels are comma-joined,
# so "a,b" would silently register two labels) and path separators.
need_name() { # flag value
  case "$2" in
    ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) echo "provision-host.sh: $1 must match [A-Za-z0-9][A-Za-z0-9._-]*, got '$2'" >&2; usage >&2; exit 2 ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --token-file) [ $# -ge 2 ] || { usage >&2; exit 2; }; TOKEN_FILE="$2"; shift 2 ;;
    --fleet-config) [ $# -ge 2 ] || { usage >&2; exit 2; }; FLEET_CONFIG_SRC="$2"; shift 2 ;;
    --dry-run) MODE="dry-run"; shift ;;
    --status) MODE="status"; shift ;;
    --baseline-only) MODE="baseline-only"; shift ;;
    --vm-name) [ $# -ge 2 ] || { usage >&2; exit 2; }; need_name "$1" "$2"; VM_NAME_OVERRIDE="$2"; shift 2 ;;
    --host) [ $# -ge 2 ] || { usage >&2; exit 2; }; HOST="$2"; shift 2 ;;
    --linux-count) [ $# -ge 2 ] || { usage >&2; exit 2; }; need_uint "$1" "$2"; LINUX_RUNNER_COUNT="$2"; shift 2 ;;
    --vm-cpus) [ $# -ge 2 ] || { usage >&2; exit 2; }; need_uint "$1" "$2"; VM_CPUS="$2"; shift 2 ;;
    --vm-memory) [ $# -ge 2 ] || { usage >&2; exit 2; }; need_uint "$1" "$2"; VM_MEMORY_GIB="$2"; shift 2 ;;
    --label) [ $# -ge 2 ] || { usage >&2; exit 2; }; need_name "$1" "$2"; EXTRA_LABELS="${EXTRA_LABELS:+${EXTRA_LABELS},}$2"; shift 2 ;;
    --no-macos) NO_MACOS=1; shift ;;
    --no-linux) NO_LINUX=1; shift ;;
    --legacy-names) LEGACY_NAMES=1; shift ;;
    --no-register) NO_REGISTER=1; shift ;;
    --with-agent) WITH_AGENT=1; shift ;;
    --jit-slots) [ $# -ge 2 ] || { usage >&2; exit 2; }; case "$2" in ''|*[!0-9]*) echo "provision-host.sh: --jit-slots needs a non-negative integer, got '$2'" >&2; usage >&2; exit 2 ;; esac; JIT_SLOTS="$((10#$2))"; shift 2 ;;
    --refuse-if-busy) REFUSE_IF_BUSY=1; shift ;;
    --no-pause-marker) SEND_PAUSE_MARKER=0; shift ;;
    --no-recycle-schedule) RECYCLE_SCHEDULE=0; shift ;;
    --recycle-every-hours) [ $# -ge 2 ] || { usage >&2; exit 2; }; need_uint "$1" "$2"; RECYCLE_EVERY_HOURS="$((10#$2))"; shift 2 ;;
    --recycle-min-uptime-hours) [ $# -ge 2 ] || { usage >&2; exit 2; }; need_uint "$1" "$2"; RECYCLE_MIN_UPTIME_HOURS="$((10#$2))"; shift 2 ;;
    --recycle-pressure-min-uptime-hours) [ $# -ge 2 ] || { usage >&2; exit 2; }; need_uint "$1" "$2"; RECYCLE_PRESSURE_MIN_UPTIME_HOURS="$((10#$2))"; shift 2 ;;
    --refresh-recycle-only) REFRESH_RECYCLE_ONLY=1; shift ;;
    --agent-key-file) [ $# -ge 2 ] || { usage >&2; exit 2; }; [ -n "$2" ] || { echo "provision-host.sh: --agent-key-file needs a path, got ''" >&2; exit 2; }; AGENT_KEY_FILE="$2"; shift 2 ;;
    --telemetry-key-file) [ $# -ge 2 ] || { usage >&2; exit 2; }; [ -n "$2" ] || { echo "provision-host.sh: --telemetry-key-file needs a path, got ''" >&2; exit 2; }; TELEMETRY_KEY_FILE="$2"; shift 2 ;;
    --server-url) [ $# -ge 2 ] || { usage >&2; exit 2; }; [ -n "$2" ] || { echo "provision-host.sh: --server-url needs a URL, got ''" >&2; exit 2; }; SERVER_URL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

# --host is interpolated into runner names, labels, paths and plist keys, so
# keep it to a conservative DNS-label shape. Required: defaulting it would let a
# forgotten flag silently act as another host.
case "$HOST" in
  '') echo "provision-host.sh: --host <name> is required" >&2; usage >&2; exit 2 ;;
  [!a-z0-9]*|*[!a-z0-9-]*|*-) echo "provision-host.sh: --host must match [a-z0-9]([a-z0-9-]*[a-z0-9])?, got '${HOST}'" >&2; exit 2 ;;
esac

# XACA-1461: --no-linux --no-macos leaves nothing to provision, and --baseline-only is the
# Linux guest baseline only. Both are usage errors, checked before any side effect (dry-run too).
if [ "$NO_LINUX" = "1" ] && [ "$NO_MACOS" = "1" ]; then
  echo "provision-host.sh: --no-linux and --no-macos together leave nothing to provision" >&2
  usage >&2
  exit 2
fi
if [ "$NO_LINUX" = "1" ] && [ "$MODE" = "baseline-only" ]; then
  echo "provision-host.sh: --no-linux cannot be combined with --baseline-only (the guest baseline is the Linux side)" >&2
  usage >&2
  exit 2
fi

# XACA-1937: host rename M1Mini -> Romulus, M4Mini -> Vulcan, with a DUAL-NAME WINDOW
# (closes under XACA-1936). Same table as CIH_HOST_ALIASES in lib/ci-host-lib.sh.
# NAMING RULE: a provision under the NEW name must produce the file/daemon names the
# live host ALREADY has, so a re-run on it is never a rename. So two keys:
#   HOST      as typed: GitHub runner names (<host>-linux-N, <host>-macos-1), the runner
#             label, the reporter/agent `machine`, the log prefix and the recycle
#             daemon's `--host` argument (ci-host.sh resolves either spelling).
#   NAME_KEY  the legacy naming key: daemon labels, VM name, the provision manifest
#             (<state-dir>/<key>.provision-manifest) and the recycle log files.
#             romulus -> m1mini, and --host romulus IMPLIES --legacy-names (the live
#             Romulus runs the unsuffixed com.doublenode.ci-runner.* daemons + VM ci-linux);
#             vulcan -> m4mini (com.doublenode.ci-runner.m4mini.*, VM ci-linux-m4mini).
#             Old names map to themselves and keep their historical behaviour exactly.
case "$HOST" in
  romulus|m1mini) NAME_KEY=m1mini ;;
  vulcan|m4mini) NAME_KEY=m4mini ;;
  *) NAME_KEY="$HOST" ;;
esac
[ "$HOST" != "romulus" ] || LEGACY_NAMES=1

# --legacy-names reproduces M1Mini's live unsuffixed VM/daemon names. On any
# other host it would plan a colliding `ci-linux` VM (and its 6 GiB default),
# so it is M1Mini/Romulus-only (XACA-1436-014, XACA-1937).
if [ "$LEGACY_NAMES" = "1" ] && [ "$NAME_KEY" != "m1mini" ]; then
  echo "provision-host.sh: --legacy-names is only valid with --host m1mini or romulus, got '${HOST}'" >&2
  exit 2
fi

# XACA-2079: the pressure floor is an EARLIER recycle under memory pressure; above the normal floor it
# could never fire (the normal path recycles first), so it is a usage error, not a silent no-op.
if [ "$RECYCLE_PRESSURE_MIN_UPTIME_HOURS" -gt "$RECYCLE_MIN_UPTIME_HOURS" ]; then
  echo "provision-host.sh: --recycle-pressure-min-uptime-hours (${RECYCLE_PRESSURE_MIN_UPTIME_HOURS}) must not exceed --recycle-min-uptime-hours (${RECYCLE_MIN_UPTIME_HOURS})" >&2
  exit 2
fi
# XACA-2079: --refresh-recycle-only touches the recycle daemon and its runtime copy and NOTHING else, so a
# flag that only means something to another stage (or deletes a key/token file on exit) is refused rather
# than silently ignored. VM-size / --linux-count / --no-macos are accepted: the provision-m1mini.sh wrapper
# always passes them, and they do not affect the recycle daemon.
if [ "$REFRESH_RECYCLE_ONLY" = "1" ]; then
  case "$MODE" in status|baseline-only) echo "provision-host.sh: --refresh-recycle-only cannot be combined with --status or --baseline-only" >&2; exit 2 ;; esac
  [ "$NO_LINUX" = "0" ] || { echo "provision-host.sh: --refresh-recycle-only with --no-linux: a host without a VM has no recycle daemon" >&2; exit 2; }
  if [ -n "$TOKEN_FILE" ] || [ -n "$AGENT_KEY_FILE" ] || [ -n "$TELEMETRY_KEY_FILE" ] || [ "$WITH_AGENT" = "1" ] \
     || [ -n "$SERVER_URL" ] || [ -n "$JIT_SLOTS" ]; then
    echo "provision-host.sh: --refresh-recycle-only takes no --token-file/--agent-key-file/--telemetry-key-file/--with-agent/--server-url/--jit-slots (it changes only the recycle daemon)" >&2
    exit 2
  fi
fi

# ── Agent / --no-register flag validation (XACA-1442), all rc 2 ──────────
agent_usage_err() { echo "provision-host.sh: $*" >&2; exit 2; }
if [ "$WITH_AGENT" != "1" ]; then
  [ -z "$AGENT_KEY_FILE" ] || agent_usage_err "--agent-key-file requires --with-agent"
  [ -z "$SERVER_URL" ] || agent_usage_err "--server-url requires --with-agent"
  [ -z "$JIT_SLOTS" ] || agent_usage_err "--jit-slots requires --with-agent"
fi
[ -z "$JIT_SLOTS" ] || [ "$NO_LINUX" != "1" ] || [ "$JIT_SLOTS" = "0" ] || agent_usage_err "--jit-slots ${JIT_SLOTS} cannot be combined with --no-linux (no VM, no Linux slots)"
if [ "$WITH_AGENT" = "1" ] && [ "$MODE" = "baseline-only" ]; then
  agent_usage_err "--with-agent cannot be combined with --baseline-only"
fi
if [ "$NO_REGISTER" = "1" ]; then
  [ -z "$TOKEN_FILE" ] || agent_usage_err "--no-register and --token-file are mutually exclusive"
  [ "$MODE" != "baseline-only" ] || agent_usage_err "--no-register cannot be combined with --baseline-only"
fi
case "$AGENT_KEY_FILE" in
  -*) agent_usage_err "--agent-key-file must be a path, got '${AGENT_KEY_FILE}'" ;;
esac

# Server URL: https only, and a conservative character set, because the value
# is written into agent.json by printf (no JSON escaping) and must never carry
# whitespace, quotes or a backslash. '@' (userinfo), '?' (query) and '#'
# (fragment) are refused too: the agent's validate_server_url rejects them, so
# a host provisioned with one would be installed but never poll. Returns 0 ok /
# 1 refused.
agent_url_ok() {
  case "$1" in
    https://?*) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *[!A-Za-z0-9._~:/%+=-]*) return 1 ;;
  esac
  return 0
}
if [ -n "$SERVER_URL" ] && ! agent_url_ok "$SERVER_URL"; then
  agent_usage_err "--server-url must be an https:// URL using only [A-Za-z0-9._~:/%+=-] (no userinfo, query or fragment), got '${SERVER_URL}'"
fi

# The per-host key must be ONE line shaped fcp_ + exactly 43 [A-Za-z0-9_-] (the
# XACA-1441 contract C1; the agent's HOST_KEY_RE refuses any other length, so a
# shorter or longer key would be installed and then never poll). The
# fleet-wide telemetry token has no such prefix, so it is refused here, before
# any mode touches anything. Read via redirect; the value is never printed and
# never in argv. Returns 0 ok, 1 refused (wrong shape), 2 unreadable.
agent_key_check() { # path
  local first="" second=""
  [ -f "$1" ] && [ -r "$1" ] || return 2
  { IFS= read -r first || true; IFS= read -r second || true; } <"$1"
  first="${first%$'\r'}"
  second="${second%$'\r'}"
  [ -z "$second" ] || return 1       # a second non-empty line: not a bare key file
  case "$first" in
    fcp_?*) ;;
    *) return 1 ;;
  esac
  case "${first#fcp_}" in
    # Spelled out, not [A-Za-z]: bash 3.2 collates ranges by locale (XACA-1422-014).
    *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-]*) return 1 ;;
  esac
  [ "${#first}" -eq 47 ] || return 1   # "fcp_" (4) + 43
  return 0
}
if [ -n "$AGENT_KEY_FILE" ] && [ "$MODE" != "status" ]; then
  _rc=0; agent_key_check "$AGENT_KEY_FILE" || _rc=$?
  case "$_rc" in
    0) ;;
    1) agent_usage_err "--agent-key-file does not hold a per-host key (one line, fcp_ + 43 chars of [A-Za-z0-9_-]); refusing. The fleet-wide token must never be placed here (XACA-1422)." ;;
    *) [ "$MODE" = "dry-run" ] || agent_usage_err "--agent-key-file not readable: ${AGENT_KEY_FILE}" ;;
  esac
fi

# XACA-1422: the reporter's per-host telemetry key is ONE line shaped fct_ +
# exactly 43 [A-Za-z0-9_-] (server TELEMETRY_KEY_RE). The fleet-wide token and
# the fcp_ dispatch key do not match, so they are refused before any mode
# touches anything. Read via redirect; never printed, never in argv.
# Returns 0 ok, 1 refused (wrong shape), 2 unreadable.
telemetry_key_check() { # path
  local first="" second=""
  [ -f "$1" ] && [ -r "$1" ] || return 2
  { IFS= read -r first || true; IFS= read -r second || true; } <"$1"
  first="${first%$'\r'}"
  second="${second%$'\r'}"
  [ -z "$second" ] || return 1
  case "$first" in
    fct_?*) ;;
    *) return 1 ;;
  esac
  case "${first#fct_}" in
    # Spelled out, not [A-Za-z]: bash 3.2 collates ranges by locale (XACA-1422-014).
    *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-]*) return 1 ;;
  esac
  [ "${#first}" -eq 47 ] || return 1   # "fct_" (4) + 43
  return 0
}
case "$TELEMETRY_KEY_FILE" in
  -*) agent_usage_err "--telemetry-key-file must be a path, got '${TELEMETRY_KEY_FILE}'" ;;
esac
if [ -n "$TELEMETRY_KEY_FILE" ] && [ "$MODE" = "baseline-only" ]; then
  agent_usage_err "--telemetry-key-file cannot be combined with --baseline-only (no reporter is staged)"
fi
if [ -n "$TELEMETRY_KEY_FILE" ] && [ "$MODE" != "status" ]; then
  _rc=0; telemetry_key_check "$TELEMETRY_KEY_FILE" || _rc=$?
  case "$_rc" in
    0) ;;
    1) agent_usage_err "--telemetry-key-file does not hold a per-host telemetry key (one line, fct_ + 43 chars of [A-Za-z0-9_-]); refusing. The fleet-wide token must never be placed on this host (XACA-1422)." ;;
    *) [ "$MODE" = "dry-run" ] || agent_usage_err "--telemetry-key-file not readable: ${TELEMETRY_KEY_FILE}" ;;
  esac
fi

# Everything that used to be a hardcoded `m1mini` / unsuffixed constant.
derive_names() {
  local sfx=".${NAME_KEY}"
  VM_MEMORY="${VM_MEMORY_GIB}GiB"
  RUNNER_LABELS="${HOST}${EXTRA_LABELS:+,${EXTRA_LABELS}}"
  MAC_RUNNER_NAME="${HOST}-macos-1"
  REPORTER_MACHINE="$HOST"
  if [ "$LEGACY_NAMES" = "1" ]; then
    sfx=""
    VM_NAME="ci-linux"
  else
    VM_NAME="ci-linux-${NAME_KEY}"
  fi
  [ -z "$VM_NAME_OVERRIDE" ] || VM_NAME="$VM_NAME_OVERRIDE"
  LABEL_VM="com.doublenode.ci-runner${sfx}.lima-vm"
  LABEL_MAC="com.doublenode.ci-runner${sfx}.macos"
  LABEL_REPORTER="com.doublenode.ci-runner${sfx}.reporter"
  LABEL_AGENT="com.doublenode.ci-runner${sfx}.agent"
  LABEL_RECYCLE="com.doublenode.ci-runner${sfx}.recycle"
  PLIST_VM="${LD_DIR}/${LABEL_VM}.plist"
  PLIST_MAC="${LD_DIR}/${LABEL_MAC}.plist"
  PLIST_REPORTER="${LD_DIR}/${LABEL_REPORTER}.plist"
  PLIST_AGENT="${LD_DIR}/${LABEL_AGENT}.plist"
  PLIST_RECYCLE="${LD_DIR}/${LABEL_RECYCLE}.plist"
}
derive_names

log()  { printf '[provision-%s] %s\n' "$HOST" "$*"; }
warn() { printf '[provision-%s] WARN: %s\n' "$HOST" "$*" >&2; }
die()  { printf '[provision-%s] ERROR: %s\n' "$HOST" "$*" >&2; exit 1; }
plan() { printf '[dry-run] %s\n' "$*"; }

# ── Helpers ───────────────────────────────────────────────────────────────
# Run a command as ci-runner with a known PATH/HOME. In baseline-only mode we
# are a developer on a scratch VM, so run as ourselves. `sudo -n`: never
# prompt (status/dry-run as a non-sudoer must fail fast, not hang).
as_ci() {
  if [ "$MODE" = "baseline-only" ] || [ "$(id -un)" = "$CI_USER" ]; then
    env PATH="$CI_PATH" "$@"
  else
    sudo -n -u "$CI_USER" -H env PATH="$CI_PATH" "$@"
  fi
}

# Can we act as ci-runner at all (root, or passwordless sudo)?
can_as_ci() {
  [ "$MODE" = "baseline-only" ] && return 0
  [ "$(id -un)" = "$CI_USER" ] && return 0
  sudo -n -u "$CI_USER" true >/dev/null 2>&1
}

# Guest commands. stdin is forwarded; --workdir /tmp because with no mounts
# there is no host cwd to chdir into.
guest() { as_ci "$LIMACTL" shell --workdir /tmp "$VM_NAME" -- "$@"; }

# Run a multi-line/quoted snippet in the guest via stdin. `limactl shell`
# re-parses argv through ssh's remote shell, so quoting through argv is
# fragile; stdin is not.
guest_sh() { printf '%s\n' "$1" | guest bash -s; }

# Echoes Running | Stopped | absent | unknown. Capture-first so a failed
# limactl is "absent/unknown", not a silently empty string.
vm_state() {
  local out rc
  if ! can_as_ci; then echo unknown; return 0; fi
  rc=0
  out=$(as_ci "$LIMACTL" list --format '{{.Status}}' "$VM_NAME" 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then echo absent; else echo "${out:-absent}"; fi
}

daemon_loaded() { launchctl print "system/$1" >/dev/null 2>&1; }

daemon_state() { # echoes running | loaded-idle | not-loaded
  local out
  if ! out=$(launchctl print "system/$1" 2>/dev/null); then echo "not-loaded"; return 0; fi
  if grep -q 'state = running' <<<"$out"; then echo running; else echo loaded-idle; fi
}

# XACA-1443-014. Sets VERSION, RUNNER_SHA_LINUX, RUNNER_SHA_OSX, RUNNER_SOURCE (latest|explicit|pinned|kept) and
# RUNNER_CHECKED_AT; returns 1 (CI_RUNNER_WHY set) when no VERIFIABLE runner can be chosen. Loud, never silent, when it
# could not reach GitHub. JIT one-job runners cannot disable self-update (the setting is in the server-generated JIT
# config), so the cached tarball is what keeps them current: see docs/ci-runner-runbook.md section 8.
resolve_runner_try() {
  local lib="${_PH_DIR}/lib/ci-runner-version.sh" kv="" ksl="" kso="" kat=""
  if [ ! -r "$lib" ]; then CI_RUNNER_WHY="${lib} is missing"; return 1; fi
  # shellcheck source=/dev/null
  . "$lib"
  # A runner staged earlier lets a refresh that cannot reach GitHub KEEP it rather than fall back to an older pin.
  if ci_runner_manifest_record "$NAME_KEY" 2>/dev/null && { [ -n "$CI_RR_LINUX" ] || { [ "$NO_LINUX" = "1" ] && [ -n "$CI_RR_OSX" ]; }; }; then
    if [ "$NO_LINUX" = "1" ]; then set -- $CI_RR_OSX; else set -- $CI_RR_LINUX; fi
    kv="$1"; ksl="$2"
    if [ -n "$CI_RR_OSX" ]; then set -- $CI_RR_OSX; if [ "$1" = "$kv" ]; then kso="$2"; fi; fi
    # --no-macos hosts record no macOS runner; the macOS digest is unused there, so any valid digest will do.
    if [ "$NO_MACOS" = "1" ] && [ -z "$kso" ]; then kso="$ksl"; fi
    # --no-linux hosts record no Linux runner: the kept digest is the macOS one, and the unused Linux digest mirrors it.
    if [ "$NO_LINUX" = "1" ]; then kso="$ksl"; fi
    kat="$CI_RR_CHECKED_AT"
  fi
  ci_runner_resolve "${_PH_DIR}/runner-pin.conf" "${RUNNER_VERSION:-}" "$kv" "$ksl" "$kso" "$kat" || return 1
  VERSION="$CI_RUNNER_VERSION"; RUNNER_SHA_LINUX="$CI_RUNNER_SHA_LINUX"; RUNNER_SHA_OSX="$CI_RUNNER_SHA_OSX"
  RUNNER_SOURCE="$CI_RUNNER_SOURCE"
  RUNNER_CHECKED_AT="${CI_RUNNER_CHECKED_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  return 0
}
resolve_runner() {
  resolve_runner_try || die "cannot choose an actions/runner to stage: ${CI_RUNNER_WHY}"
  if [ -n "$CI_RUNNER_NOTICE" ]; then warn "${CI_RUNNER_NOTICE}"; fi
  log "actions/runner version: ${VERSION} (${RUNNER_SOURCE}; sha256 linux-arm64 ${RUNNER_SHA_LINUX%${RUNNER_SHA_LINUX#????????}}..., osx-arm64 ${RUNNER_SHA_OSX%${RUNNER_SHA_OSX#????????}}...)"
}

# Install a LaunchDaemon plist produced by generator function $2. Returns 0 if
# it wrote a changed file, 1 if the installed file already matched. (A
# generator, not stdin: `die` inside a pipeline stage would only exit that
# subshell and read as "unchanged".)
install_plist() {
  local dest="$1" gen="$2" tmp
  tmp=$(mktemp /tmp/ci-runner-plist.XXXXXX)
  "$gen" >"$tmp"
  if ! plutil -lint "$tmp" >/dev/null; then rm -f "$tmp"; die "generated plist for $dest failed plutil -lint"; fi
  if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then rm -f "$tmp"; return 1; fi
  install -m 644 -o root -g wheel "$tmp" "$dest"
  rm -f "$tmp"
  return 0
}

# (Re)load a daemon: bootstrap if absent, bootout+bootstrap if its plist
# changed. Sets LOADED_FRESH=1 when this call (re)started the job.
LOADED_FRESH=0
ensure_daemon_loaded() { # label plist changed(0|1)
  local label="$1" plist="$2" changed="$3"
  LOADED_FRESH=0
  if daemon_loaded "$label" && [ "$changed" = "1" ]; then
    launchctl bootout "system/$label" || warn "bootout $label returned non-zero"
  fi
  if ! daemon_loaded "$label"; then
    launchctl bootstrap system "$plist"
    LOADED_FRESH=1
    log "loaded daemon $label"
  else
    log "daemon $label already loaded"
  fi
}

# ── Lima VM definition ────────────────────────────────────────────────────
# `mounts: []` in YAML does NOT remove the template's default home mount
# (measured on Lima 2.2.0: lists merge). Only `--mount-none` does. The YAML
# line is kept as documentation; the flag is the control; the post-start
# guest check is the proof.
vm_yaml() {
  cat <<EOF
minimumLimaVersion: "2.0.0"
base: template:ubuntu-24.04
vmType: vz
cpus: ${VM_CPUS}
memory: ${VM_MEMORY}
disk: ${VM_DISK}
mounts: []
containerd:
  system: false
  user: false
EOF
}

# ── LaunchDaemon plists ───────────────────────────────────────────────────
plist_vm() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL_VM}</string>
  <key>UserName</key><string>${CI_USER}</string>
  <key>GroupName</key><string>${CI_GROUP}</string>
  <!-- XACA-1386: after an UNCLEAN host shutdown (crash/power loss, measured
       2026-10-02) lima leaves a stale ha.sock/ha.pid, and a bare
       \`limactl start\` dies on it ("dial unix .../ha.sock: connection refused"),
       so this run-once job never brought the VM back. If the VM is not
       Running, remove the stale *.pid / *.sock / *.tmp files (the same set
       \`limactl stop -f\` removes), then start. Deliberately NOT \`stop -f\`:
       it SIGKILLs the PIDs recorded in the stale pid files, and after a
       reboot those PIDs belong to unrelated processes (measured: it tried to
       kill PID 341, refused only because another user owned it; a ci-runner
       process such as the macOS Runner.Listener would have been killed).
       A Running VM is left alone (manual kickstart is safe). Cleanup runs
       ONLY on a positively observed Stopped/Broken status: if \`limactl list\`
       itself fails (empty or unexpected status) nothing is deleted, because
       the VM might be live (PR #1025 review, XACA-1386-024). -->
  <key>ProgramArguments</key>
  <array>
    <string>/bin/sh</string><string>-c</string>
    <string>st=\$("\$0" list --format '{{.Status}}' "\$1" 2>/dev/null); case "\$st" in Running) exit 0 ;; Stopped|Broken) d="\$HOME/.lima/\$1"; [ -d "\$d" ] &amp;&amp; rm -f "\$d"/*.pid "\$d"/*.sock "\$d"/*.tmp ;; esac; exec "\$0" start --tty=false "\$1"</string>
    <string>${LIMACTL}</string><string>${VM_NAME}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>${CI_HOME}</string>
    <key>PATH</key><string>${CI_PATH}</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <!-- limactl start exits once the VM is booted; the hostagent that keeps it
       alive is its child. Without this launchd reaps it when the job exits. -->
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>${LOG_DIR}/lima-vm.out.log</string>
  <key>StandardErrorPath</key><string>${LOG_DIR}/lima-vm.err.log</string>
</dict>
</plist>
EOF
}

plist_mac() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL_MAC}</string>
  <key>UserName</key><string>${CI_USER}</string>
  <key>GroupName</key><string>${CI_GROUP}</string>
  <key>WorkingDirectory</key><string>${MAC_RUNNER_DIR}</string>
  <key>ProgramArguments</key>
  <array><string>${MAC_RUNNER_DIR}/runsvc.sh</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>${CI_HOME}</string>
    <key>PATH</key><string>${CI_PATH}</string>
    <key>ACTIONS_RUNNER_SVC</key><string>1</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>${LOG_DIR}/macos-runner.out.log</string>
  <key>StandardErrorPath</key><string>${LOG_DIR}/macos-runner.err.log</string>
</dict>
</plist>
EOF
}

# Reporter environment, derived from the SAME values the stage_* functions
# provision, so the telemetry describes this host and not the reporter's
# built-in M1Mini defaults (XACA-1436-017). Names/dirs/labels are validated
# (need_name / --host regex) so nothing here needs XML escaping.
reporter_linux_runners() { # "<host>-linux-1=/opt/actions-runner-1 ..."
  local i=1 out=""
  while [ "$i" -le "$LINUX_RUNNER_COUNT" ]; do
    out="${out:+${out} }${HOST}-linux-${i}=/opt/actions-runner-${i}"
    i=$((i + 1))
  done
  printf '%s' "$out"
}

# The plist <dict> body for the macOS side. Under --no-macos the reporter gets
# an explicitly EMPTY CI_RUNNER_MAC_RUNNER (set-but-empty = "no macOS runner";
# unset would fall back to the M1Mini default and report a phantom runner).
# The Linux side of the plist (XACA-1461). Under --no-linux the reporter gets an explicitly EMPTY
# CI_RUNNER_VM_NAME (set-but-empty = "this host has no VM"; unset would fall back to `ci-linux`) and an
# empty CI_RUNNER_LINUX_RUNNERS / CI_RUNNER_LABELS_LINUX, the Linux twin of reporter_mac_env's override.
reporter_linux_env() { # linux_runners
  if [ "$NO_LINUX" = "1" ]; then
    printf '    <key>CI_RUNNER_VM_NAME</key><string></string>\n'
    printf '    <key>CI_RUNNER_LINUX_RUNNERS</key><string></string>\n'
    printf '    <key>CI_RUNNER_LABELS_LINUX</key><string></string>\n'
  else
    printf '    <key>CI_RUNNER_VM_NAME</key><string>%s</string>\n' "$VM_NAME"
    printf '    <key>CI_RUNNER_LINUX_RUNNERS</key><string>%s</string>\n' "$1"
    printf '    <key>CI_RUNNER_LABELS_LINUX</key><string>self-hosted,Linux,ARM64,%s</string>\n' "$RUNNER_LABELS"
  fi
}

reporter_mac_env() {
  if [ "$NO_REGISTER" = "1" ]; then
    # XACA-1442: nothing is registered, so there is no persistent macOS runner
    # to report either (same explicit-empty override as --no-macos).
    printf '    <key>CI_RUNNER_MAC_RUNNER</key><string></string>\n'
  elif [ "$NO_MACOS" = "1" ]; then
    printf '    <key>CI_RUNNER_MAC_RUNNER</key><string></string>\n'
  else
    printf '    <key>CI_RUNNER_MAC_RUNNER</key><string>%s=%s</string>\n' "$MAC_RUNNER_NAME" "$MAC_RUNNER_DIR"
    printf '    <key>CI_RUNNER_MAC_LABEL</key><string>%s</string>\n' "$LABEL_MAC"
    printf '    <key>CI_RUNNER_MAC_USER</key><string>%s</string>\n' "$CI_USER"
    printf '    <key>CI_RUNNER_LABELS_MAC</key><string>self-hosted,macOS,ARM64,%s</string>\n' "$RUNNER_LABELS"
  fi
}

plist_reporter() {
  local linux_env mac_env
  linux_env=$(reporter_linux_env "$(reporter_linux_runners)")
  mac_env=$(reporter_mac_env)
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL_REPORTER}</string>
  <key>UserName</key><string>${CI_USER}</string>
  <key>GroupName</key><string>${CI_GROUP}</string>
  <!-- One run per launch. launchd never overlaps a still-running instance, so
       a slow run just skips ticks. No secret here: URL and key come from
       ${REPORTER_CFG} (mode 600). Homebrew is not on launchd's PATH; the
       reporter and this PATH use full locations. -->
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>${REPORTER_DEST}</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>${CI_HOME}</string>
    <key>PATH</key><string>${CI_PATH}</string>
    <key>CI_RUNNER_MACHINE</key><string>${REPORTER_MACHINE}</string>
${linux_env}
    <key>CI_RUNNER_DISK_PATH</key><string>${CI_HOME}</string>
${mac_env}
  </dict>
  <key>StartInterval</key><integer>${REPORTER_INTERVAL}</integer>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
  <key>StandardOutPath</key><string>${LOG_DIR}/reporter.out.log</string>
  <key>StandardErrorPath</key><string>${LOG_DIR}/reporter.err.log</string>
</dict>
</plist>
EOF
}

# Fleet CI Pool agent daemon (XACA-1442). Deliberately NO UserName/GroupName:
# launchd then runs it as root (plan D2: a ci-runner-owned agent would hand the
# dispatch key to every macOS job). No secret here: the key lives in
# ${AGENT_KEY} (root:wheel 0600) and is read by the agent each poll; the only
# environment is PATH and the config path.
plist_agent() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL_AGENT}</string>
  <key>ProgramArguments</key>
  <array><string>/usr/bin/python3</string><string>${AGENT_DEST}</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>${CI_PATH}</string>
    <key>CI_POOL_AGENT_CONFIG</key><string>${AGENT_CFG}</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>${AGENT_LOG_DIR}/launchd.out.log</string>
  <key>StandardErrorPath</key><string>${AGENT_LOG_DIR}/launchd.err.log</string>
</dict>
</plist>
EOF
}

# ── RECYCLE SCHEDULE (XACA-1708-005) ──────────────────────────────────────
# Interval LaunchDaemon, root (like the agent: ci-host.sh uses `sudo -n`, which root has, and limactl
# runs as ci-runner through it). RunAtLoad is false so provisioning never restarts a VM as a side
# effect; the first run is one interval later. `--if-idle` makes every tick a safe NOOP while a job
# runs; a BUSY (rc 13) tick simply tries again next interval. Absent while the host has no Linux lane.
# The recycle's busy check is LOCAL (Runner.Worker + pool agent slots.json): root has no gh login and the
# daemon carries no GitHub token or GH_CONFIG_DIR.
#
# XACA-2079: memory-pressure recycle. A 6 GiB VM fills its page cache in ~6 h, macOS memory pressure reaches
# level 2 and the pool marks the host ineligible long before the 24 h --min-uptime floor. So the daemon also
# passes --pressure-min-uptime (default 1 h): an idle host under pressure recycles once the VM is up that
# long. The interval dropped from 6 h to 1 h so the pressure check runs hourly; a tick with no pressure and
# a young VM is a read-only NOOP, and the 1 h floor bounds it to at most one recycle per hour (no thrash).
#
# DEPLOY PATH (XACA-2079-003). The daemon runs the root-owned COPY in ${RECYCLE_RUNTIME_DIR}, staged at
# provision time, so `brew upgrade` alone changes nothing on a host. After an upgrade that touches the
# recycle (ci-host.sh, lib/ci-host-lib.sh or this plist), re-stage it with --refresh-recycle-only: it
# re-copies the runtime (cmp-guarded), rewrites the plist and reloads ONLY the recycle label when it
# changed. No VM, runner, reporter or agent is touched, no manifest is written (the rest of the host is
# not converged, so `aiteamforge ci` must keep reporting it as behind), and it refuses while a recycle is
# running or while launchd has the label disabled. It needs the host's ORIGINAL naming flags (refused when
# the VM daemon plist those names imply is absent, so a mistyped --host cannot install a second daemon).
# Use the --host spelling the host was provisioned with, so the plist's --host argument does not change:
#   K="$(brew --prefix aiteamforge)/libexec/share/scripts/ci-runner"
#   Romulus (M1Mini, legacy unsuffixed labels, com.doublenode.ci-runner.recycle):
#     sudo bash "$K/provision-host.sh" --host m1mini --legacy-names --refresh-recycle-only
#   Vulcan (M4Mini, com.doublenode.ci-runner.m4mini.recycle):
#     sudo bash "$K/provision-host.sh" --host m4mini --refresh-recycle-only
#   (--host romulus / --host vulcan address the same daemons; romulus implies --legacy-names.)
# Preview first by swapping `sudo bash` for `bash` and adding --dry-run. A host enabled through
# `aiteamforge ci enable` (state file) gets the same change from `aiteamforge ci refresh` (full re-provision).
recycle_enabled() { [ "$RECYCLE_SCHEDULE" = "1" ] && [ "$NO_LINUX" = "0" ]; }

plist_recycle() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL_RECYCLE}</string>
  <!-- No UserName: root, see the comment above plist_recycle in provision-host.sh. No secret here. -->
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${RECYCLE_RUNTIME_DIR}/ci-host.sh</string>
    <string>recycle</string>
    <string>--host</string><string>${HOST}</string>
    <string>--if-idle</string>
    <string>--min-uptime</string><string>$((RECYCLE_MIN_UPTIME_HOURS * 3600))</string>
    <string>--pressure-min-uptime</string><string>$((RECYCLE_PRESSURE_MIN_UPTIME_HOURS * 3600))</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>${CI_PATH}</string>
    <!-- XACA-1708-007: pin the dirs the agent was provisioned with; a default here would read a
         missing slots.json / marker as "no slots" on an overridden host. -->
    <key>CIH_AGENT_STATE_DIR</key><string>${AGENT_STATE_DIR}</string>
    <key>CIH_STATE_DIR</key><string>${MANIFEST_DIR}</string>
  </dict>
  <key>StartInterval</key><integer>$((RECYCLE_EVERY_HOURS * 3600))</integer>
  <key>RunAtLoad</key><false/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>${RECYCLE_LOG_DIR}/recycle.${NAME_KEY}.out.log</string>
  <key>StandardErrorPath</key><string>${RECYCLE_LOG_DIR}/recycle.${NAME_KEY}.err.log</string>
</dict>
</plist>
EOF
}

# Copy ci-host.sh, its lib and provision-host.sh to the root-owned runtime dir (cmp-guarded: a re-run
# with identical sources writes nothing). Sources come from this script's own directory.
stage_recycle_runtime() {
  local f
  for f in ci-host.sh provision-host.sh lib/ci-host-lib.sh; do
    [ -f "${_PH_DIR}/${f}" ] || die "recycle schedule: source not found: ${_PH_DIR}/${f} (re-run with --no-recycle-schedule to skip it)"
  done
  install -d -m 755 -o root -g wheel "$RECYCLE_RUNTIME_DIR" "${RECYCLE_RUNTIME_DIR}/lib" "$RECYCLE_LOG_DIR"
  for f in ci-host.sh provision-host.sh lib/ci-host-lib.sh; do
    if install_if_changed "${_PH_DIR}/${f}" "${RECYCLE_RUNTIME_DIR}/${f}" 755 root wheel; then log "installed ${RECYCLE_RUNTIME_DIR}/${f}"; fi
  done
  return 0
}

# Install (or, when disabled, remove) the recycle daemon. Touches ONLY its own label: no other daemon
# is booted out, bootstrapped or kickstarted, whatever changed here.
stage_recycle() {
  local pchanged=0
  if ! recycle_enabled; then
    if [ "$NO_LINUX" = "1" ]; then
      log "recycle schedule: skipped (--no-linux: no VM to recycle)"
    elif [ -e "$PLIST_RECYCLE" ] || daemon_loaded "$LABEL_RECYCLE"; then
      if daemon_loaded "$LABEL_RECYCLE"; then launchctl bootout "system/$LABEL_RECYCLE" || warn "bootout $LABEL_RECYCLE returned non-zero"; fi
      rm -f "$PLIST_RECYCLE"
      log "recycle schedule disabled (--no-recycle-schedule): removed ${LABEL_RECYCLE}"
    else
      log "recycle schedule disabled (--no-recycle-schedule): nothing installed"
    fi
    return 0
  fi
  stage_recycle_runtime
  if install_plist "$PLIST_RECYCLE" plist_recycle; then pchanged=1; log "wrote $PLIST_RECYCLE"; fi
  ensure_daemon_loaded "$LABEL_RECYCLE" "$PLIST_RECYCLE" "$pchanged"
  return 0
}

# ── Guest-side scripts (run inside the VM as root) ────────────────────────
guest_baseline_script() {
  cat <<'GUEST'
#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PKGS="git curl ca-certificates unzip jq zsh bats expect tmux build-essential python3 python3-pip python3-venv gh shellcheck net-tools"
missing=""
for p in $PKGS; do dpkg -s "$p" >/dev/null 2>&1 || missing="$missing $p"; done
if [ -n "$missing" ]; then
  echo "apt: installing:$missing"
  apt-get update -qq
  # shellcheck disable=SC2086  # word-splitting of the package list is intended
  apt-get install -y -qq $missing
else
  echo "apt: baseline packages already present"
fi
if ! id runner >/dev/null 2>&1; then
  useradd -m -s /bin/bash runner
  echo "created guest user runner"
fi
# GitHub-hosted runners give the job user passwordless sudo and workflows
# rely on it (sudo apt-get). The VM is the boundary, not sudo.
SUDOERS=/etc/sudoers.d/90-runner
if ! grep -qs '^runner ALL=(ALL) NOPASSWD:ALL$' "$SUDOERS"; then
  echo 'runner ALL=(ALL) NOPASSWD:ALL' >"$SUDOERS.tmp"
  chmod 440 "$SUDOERS.tmp"
  visudo -cf "$SUDOERS.tmp" >/dev/null
  mv "$SUDOERS.tmp" "$SUDOERS"
  echo "installed $SUDOERS"
fi
GUEST
}

# Args: IDX VERSION NAME LABELS URL REGISTER(1|0) SHA256. Token = first stdin line. SHA256 = the expected digest of the
# linux-arm64 tarball (XACA-1443-014): required, 64 hex. No digest, or a mismatch, refuses to stage (it used to skip the
# check when the digest could not be read). A cached tarball is re-verified too, and other versions are pruned.
guest_runner_script() {
  cat <<'GUEST'
#!/bin/bash
set -euo pipefail
IDX="$1"; VER="$2"; NAME="$3"; LABELS="$4"; URL="$5"; REGISTER="$6"; WANT="${7:-}"
case "$WANT" in ''|*[!0-9a-f]*) echo "ERROR: no valid expected sha256 for runner ${VER}; refusing to stage an unverified runner" >&2; exit 1 ;; esac
[ "${#WANT}" -eq 64 ] || { echo "ERROR: expected sha256 for runner ${VER} is not 64 hex; refusing" >&2; exit 1; }
DIR="/opt/actions-runner-${IDX}"
DIST="/opt/runner-dist"
TB="${DIST}/actions-runner-linux-arm64-${VER}.tar.gz"

mkdir -p "$DIST" "$DIR"
chown runner:runner "$DIR"

if [ -s "$TB" ] && [ "$(sha256sum "$TB" | awk '{print $1}')" != "$WANT" ]; then
  echo "cached ${TB} does not match the expected sha256; discarding it"; rm -f "$TB"
fi
if [ ! -s "$TB" ]; then
  echo "downloading actions-runner ${VER} (linux-arm64)"
  curl -fsSL -o "${TB}.part" \
    "https://github.com/actions/runner/releases/download/v${VER}/actions-runner-linux-arm64-${VER}.tar.gz"
  actual=$(sha256sum "${TB}.part" | awk '{print $1}')
  if [ "$WANT" != "$actual" ]; then
    rm -f "${TB}.part"; echo "ERROR: sha256 mismatch for runner ${VER}: expected ${WANT}, got ${actual}" >&2; exit 1
  fi
  mv "${TB}.part" "$TB"
fi
# One tarball stays in the cache: the JIT launcher extracts the NEWEST file here for every job, so an older one must go.
for f in "${DIST}"/actions-runner-linux-arm64-*.tar.gz; do
  [ -e "$f" ] || continue
  [ "$f" = "$TB" ] || rm -f "$f"
done

if [ ! -x "${DIR}/config.sh" ]; then
  sudo -u runner tar xzf "$TB" -C "$DIR"
  # Noisy (apt probes libicu80..74); keep the log, show it only on failure.
  if ! "${DIR}/bin/installdependencies.sh" >"/var/log/ci-runner-installdeps-${IDX}.log" 2>&1; then
    tail -30 "/var/log/ci-runner-installdeps-${IDX}.log" >&2; exit 1
  fi
  echo "extracted runner ${VER} into ${DIR}"
fi

if [ ! -f "${DIR}/.runner" ]; then
  if [ "$REGISTER" != "1" ]; then echo "baseline-only: not registering ${NAME}"; exit 0; fi
  # `|| true`, not `|| [ -n ... ]`: on empty stdin the latter is false and
  # set -e would exit silently before the error below could explain why.
  TOKEN=""
  IFS= read -r TOKEN || true
  TOKEN="${TOKEN%$'\r'}"
  [ -n "$TOKEN" ] || { echo "ERROR: ${NAME} is not registered and no registration token was given; re-run with --token-file" >&2; exit 1; }
  # Env var, not --token: keeps it out of every argv in the guest too.
  export ACTIONS_RUNNER_INPUT_TOKEN="$TOKEN"
  unset TOKEN
  ( cd "$DIR" && sudo -u runner -H --preserve-env=ACTIONS_RUNNER_INPUT_TOKEN \
      ./config.sh --unattended --url "$URL" --name "$NAME" \
      --labels "$LABELS" --work _work --replace )
  unset ACTIONS_RUNNER_INPUT_TOKEN
else
  echo "${NAME}: already registered (.runner present) — not re-registering"
fi

[ "$REGISTER" = "1" ] || exit 0
if [ ! -f "${DIR}/.service" ]; then
  ( cd "$DIR" && ./svc.sh install runner )
fi
svc=$(cat "${DIR}/.service")
if ! systemctl is-active --quiet "$svc"; then
  ( cd "$DIR" && ./svc.sh start )
fi
systemctl is-active "$svc"
GUEST
}

# XACA-1537-003: wire the workspace-gc hook into the PERSISTENT runner services (guest, as root).
# Args: HOOK_PATH COUNT [SYSTEMD_DIR] [OPT_DIR] [CGROUP_ROOT] [PROC_ROOT]  (the last four exist for the test fixture;
# production uses the defaults).
# One systemd drop-in per persistent unit sets ACTIONS_RUNNER_HOOK_JOB_STARTED (not the runner's dotenv file: a drop-in
# is root-owned, reviewable with `systemctl cat`, and survives a runner self-update). JIT slots never come through here.
# GAP, deliberately unchanged here: the persistent runners have no fork-defence job-started hook (only the JIT launchers
# export one), so this points at the gc hook ONLY. Adding the fork-defence hook is a separate security decision.
# A changed drop-in applies only at the unit's NEXT START, and restarting a runner mid-job KILLS the job, so a unit is
# restarted only when BOTH busy probes say idle (XACA-1537-013): the path probe (pgrep <dir>/bin/Runner.Worker) AND the
# path-independent cgroup probe ci-pool-agent.py uses (_GUEST_BUSY_SH: any Runner.Worker among the unit's cgroup.procs),
# so a self-updated runner whose worker moved still reads busy. Busy, or unknowable (either probe errs, an active unit
# with no readable cgroup) = left alone with a loud PENDING-RESTART line; the next provision/refresh re-detects it
# (drop-in newer than the unit's start time). RESIDUAL WINDOW (XACA-1537-012), stated not hidden: the probe runs
# immediately before `systemctl restart`, but a job the runner accepts in the milliseconds between them is killed and
# must be re-run. The runner has no drain-then-restart command; closing the window fully needs a GitHub-side drain.
guest_gc_wire_script() {
  cat <<'GUEST'
#!/bin/bash
set -euo pipefail
HOOK="$1"; COUNT="$2"; SYSD="${3:-/etc/systemd/system}"; OPT="${4:-/opt}"
CGROOT="${5:-/sys/fs/cgroup}"; PROCROOT="${6:-/proc}"
NAME="xaca-1537-workspace-gc.conf"
# busy <unit> <dir>: rc 0 = a job is running, 1 = idle, 2 = unknowable. Idle ONLY when both probes say idle.
busy() {
  local unit="$1" dir="$2" cg f p prc=0
  pgrep -f "${dir}/bin/Runner.Worker" >/dev/null 2>&1 || prc=$?
  [ "$prc" = 0 ] && return 0
  [ "$prc" = 1 ] || return 2
  cg=$(systemctl show -p ControlGroup --value "$unit" 2>/dev/null) || return 2
  [ -n "$cg" ] || return 2
  f="${CGROOT}${cg}/cgroup.procs"
  [ -r "$f" ] || return 2
  # No pipe into `grep -q` (XACA-1537-014): under this script's pipefail, grep -q exits at the first match, the loop
  # dies of SIGPIPE, the pipeline fails and a BUSY unit read as idle. Scan every pid's cmdline without a pipe instead.
  # The `{ ...; } 2>/dev/null` wraps the input redirect so a pid that exits mid-scan is silent.
  for p in $(cat "$f"); do
    case "$({ tr '\0' ' ' <"${PROCROOT}/${p}/cmdline"; } 2>/dev/null || true)" in
      *Runner.Worker*) return 0 ;;
    esac
  done
  return 1
}
want() {
  printf '%s\n' '# XACA-1537: consolidate git packs in this PERSISTENT runner workspace before each job (provision-host.sh owns this file).' \
    '# Deliberately ONLY the gc hook: the fork-defence job-started hook is not wired to persistent runners (separate decision).' \
    '[Service]' "Environment=ACTIONS_RUNNER_HOOK_JOB_STARTED=${HOOK}"
}
units=""; changed=""
i=1
while [ "$i" -le "$COUNT" ]; do
  dir="${OPT}/actions-runner-${i}"
  if [ ! -f "${dir}/.service" ]; then
    echo "gc-wire: runner ${i}: no ${dir}/.service (not registered); nothing to wire"
    i=$((i + 1)); continue
  fi
  unit=$(cat "${dir}/.service")
  d="${SYSD}/${unit}.d"; f="${d}/${NAME}"
  tmp=$(mktemp)
  want >"$tmp"
  if [ -f "$f" ] && cmp -s "$tmp" "$f"; then
    command rm -- "$tmp"; echo "gc-wire: ${unit}: drop-in already current"
  else
    mkdir -p "$d"; chmod 755 "$d"
    cp "$tmp" "$f"; chmod 644 "$f"; command rm -- "$tmp"
    changed="${changed} ${unit}"; echo "gc-wire: ${unit}: wrote ${f}"
  fi
  units="${units} ${i}:${unit}"
  i=$((i + 1))
done
[ -z "$changed" ] || systemctl daemon-reload

pending=0
for pair in $units; do
  i="${pair%%:*}"; unit="${pair#*:}"; dir="${OPT}/actions-runner-${i}"; f="${SYSD}/${unit}.d/${NAME}"
  need=0
  case " ${changed} " in *" ${unit} "*) need=1 ;; esac
  if [ "$need" = 0 ] && systemctl is-active --quiet "$unit"; then
    # unchanged drop-in, but is it newer than the running process? (an earlier run may have left it pending)
    ts=$(systemctl show -p ActiveEnterTimestamp --value "$unit" 2>/dev/null || true)
    start=$(date -d "$ts" +%s 2>/dev/null || echo "")
    mt=$(stat -c %Y "$f" 2>/dev/null || echo 0)
    if [ -z "$start" ] || [ "$mt" -ge "$start" ]; then need=1; fi
  fi
  if [ "$need" = 0 ]; then echo "gc-wire: ${unit}: hook already in effect"; continue; fi
  if ! systemctl is-active --quiet "$unit"; then
    echo "gc-wire: ${unit}: not running; the hook applies when it starts"; continue
  fi
  rc=0; busy "$unit" "$dir" || rc=$?
  if [ "$rc" = 1 ]; then
    systemctl restart "$unit"; echo "gc-wire: ${unit}: idle, restarted (hook now in effect)"
  else
    pending=$((pending + 1))
    echo "gc-wire: PENDING-RESTART ${unit}: $([ "$rc" = 0 ] && echo 'a job is running' || echo 'busy state unknowable (a busy probe failed)'); NOT restarted. It picks up the hook on its next restart; re-run 'aiteamforge ci refresh' when idle."
  fi
done
echo "gc-wire: done (${pending} unit(s) pending restart)"
GUEST
}

# ── Stages ────────────────────────────────────────────────────────────────
check_no_host_mounts() {
  local cfg mounts
  if [ "$NO_LINUX" = "1" ]; then log "VM isolation check skipped (--no-linux)"; return 0; fi
  cfg=$(as_ci "$LIMACTL" list --format '{{len .Config.Mounts}}' "$VM_NAME")
  [ "$cfg" = "0" ] || die "VM ${VM_NAME} has ${cfg} host mount(s) configured; refusing to continue. Delete it (limactl delete -f ${VM_NAME}) and re-run."
  mounts=$(guest_sh 'mount | grep -Ei "virtiofs|9p|sshfs" || true')
  [ -z "$mounts" ] || die "guest shows host-share mounts: ${mounts}"
  log "isolation OK: 0 configured mounts, no virtiofs/9p/sshfs in guest"
}

stage_vm() {
  local state
  if [ "$NO_LINUX" = "1" ]; then log "Lima VM skipped (--no-linux)"; return 0; fi
  state=$(vm_state)
  if [ "$state" = "absent" ]; then
    log "creating Lima VM ${VM_NAME} (${VM_CPUS} CPU / ${VM_MEMORY} / ${VM_DISK}, no mounts)"
    vm_yaml | as_ci "$LIMACTL" create --name="$VM_NAME" --tty=false --mount-none -
  else
    log "VM ${VM_NAME} exists (${state})"
  fi
}

stage_vm_running() {
  local i state
  if [ "$NO_LINUX" = "1" ]; then log "Lima VM start/daemon skipped (--no-linux)"; return 0; fi
  if [ "$MODE" = "baseline-only" ]; then
    state=$(vm_state)
    [ "$state" = "Running" ] || as_ci "$LIMACTL" start --tty=false "$VM_NAME"
    return 0
  fi
  # Daemon-driven start, so what we verify is what a reboot will do.
  local changed=0 fresh_wait=0
  if install_plist "$PLIST_VM" plist_vm; then changed=1; log "wrote $PLIST_VM"; fi
  ensure_daemon_loaded "$LABEL_VM" "$PLIST_VM" "$changed"
  [ "$LOADED_FRESH" = "1" ] && fresh_wait=1

  state=$(vm_state)
  if [ "$state" != "Running" ] && [ "$fresh_wait" = "0" ]; then
    log "VM is ${state} though its daemon is loaded; kickstarting"
    launchctl kickstart -k "system/$LABEL_VM"
    fresh_wait=1
  fi
  i=0
  while [ "$(vm_state)" != "Running" ]; do
    i=$((i + 1)); [ "$i" -le 60 ] || die "VM ${VM_NAME} not Running after 5 min; see ${LOG_DIR}/lima-vm.*.log"
    sleep 5
  done
  log "VM ${VM_NAME} is Running"
  if [ "$fresh_wait" = "1" ]; then
    log "daemon was just loaded: waiting 60 s to prove the hostagent survives job exit"
    sleep 60
    [ "$(vm_state)" = "Running" ] || die "VM stopped after the launchd job exited (AbandonProcessGroup not effective?)"
    log "VM still Running after 60 s"
  fi
}

stage_guest_baseline() {
  if [ "$NO_LINUX" = "1" ]; then log "guest baseline skipped (--no-linux)"; return 0; fi
  log "guest baseline (apt packages, runner user, sudoers)"
  guest_baseline_script | guest sudo bash -s
}

stage_linux_runners() {
  local version="$1" register="$2" i name
  if [ "$NO_LINUX" = "1" ]; then log "Linux runners skipped (--no-linux)"; return 0; fi
  guest_runner_script | guest sudo install -m 755 /dev/stdin "$GUEST_SCRIPT"
  i=1
  while [ "$i" -le "$LINUX_RUNNER_COUNT" ]; do
    name="${HOST}-linux-${i}"
    log "linux runner ${name}"
    if [ "$register" = "1" ]; then
      # No token file = converge-only run: the guest script skips registered
      # runners and fails with a clear message on an unregistered one.
      guest sudo "$GUEST_SCRIPT" "$i" "$version" "$name" "$RUNNER_LABELS" "$REPO_URL" 1 "$RUNNER_SHA_LINUX" <"${TOKEN_FILE:-/dev/null}"
    else
      guest sudo "$GUEST_SCRIPT" "$i" "$version" "$name" "$RUNNER_LABELS" "$REPO_URL" 0 "$RUNNER_SHA_LINUX" </dev/null
    fi
    i=$((i + 1))
  done
}

# XACA-1537-003: install the workspace-gc hook (root:root 755, only rewritten when it differs) and wire it into the
# persistent runner services. Runs without --with-agent: the persistent runners exist in the classic model too.
stage_guest_workspace_gc() {
  local want have meta out
  if [ "$NO_LINUX" = "1" ]; then log "workspace-gc hook skipped (--no-linux)"; return 0; fi
  # XACA-1568-004: fail closed. The hook ships in the bundle (ci-runner-bundle.sh), so a missing source is a broken
  # or stale bundle, not an "older bundle": provisioning must not report success with unbounded runner workspaces.
  [ -f "$GC_SRC" ] || die "workspace-gc hook source not found (${GC_SRC}); the bundle is incomplete. Update it: aiteamforge upgrade"
  want=$(shasum -a 256 "$GC_SRC" | awk '{print $1}')
  have=$(guest_sh "sha256sum ${GUEST_GC_DEST} 2>/dev/null | awk '{print \$1}' || true" | tr -d '[:space:]')
  if [ "$want" != "$have" ]; then
    guest sudo install -m 755 -o root -g root /dev/stdin "$GUEST_GC_DEST" <"$GC_SRC"
    log "installed guest ${GUEST_GC_DEST}"
  else
    log "guest ${GUEST_GC_DEST} already current"
  fi
  meta=$(guest_sh "stat -c '%U:%G %a' ${GUEST_GC_DEST}" | tr -d '\r')
  [ "$meta" = "root:root 755" ] || die "guest ${GUEST_GC_DEST} is '${meta}', want 'root:root 755'"
  out=$(guest_gc_wire_script | guest sudo bash -s -- "$GUEST_GC_DEST" "$LINUX_RUNNER_COUNT" 2>&1) || { printf '%s\n' "$out" >&2; die "workspace-gc drop-in wiring failed in the guest"; }
  printf '%s\n' "$out"
  case "$out" in *PENDING-RESTART*) warn "workspace-gc hook is wired but NOT yet active on a busy runner unit (see PENDING-RESTART above); re-run 'aiteamforge ci refresh' when idle" ;; esac
}

stage_macos_runner() {
  local version="$1" dist tb expected actual f
  if [ "$NO_MACOS" = "1" ]; then log "macOS runner skipped (--no-macos)"; return 0; fi
  as_ci mkdir -p "$LOG_DIR" "${CI_HOME}/runner-dist" "$MAC_RUNNER_DIR"
  dist="${CI_HOME}/runner-dist"
  tb="${dist}/actions-runner-osx-arm64-${version}.tar.gz"
  # XACA-1443-014: verified against the digest resolve_runner took from the release notes (or runner-pin.conf). A cached
  # tarball is re-verified; a download that does not match is deleted; no digest is never a pass.
  if [ -s "$tb" ] && ! ci_runner_verify_file "$tb" "$RUNNER_SHA_OSX"; then
    warn "cached ${tb} does not match the expected sha256 (or cannot be verified); discarding it"
    as_ci rm -f "$tb"
  fi
  if [ ! -s "$tb" ]; then
    log "downloading actions-runner ${version} (osx-arm64)"
    as_ci curl -fsSL -o "${tb}.part" \
      "https://github.com/actions/runner/releases/download/v${version}/actions-runner-osx-arm64-${version}.tar.gz"
    actual=$(as_ci shasum -a 256 "${tb}.part" | awk '{print $1}')
    expected="$RUNNER_SHA_OSX"
    if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
      as_ci rm -f "${tb}.part"; die "sha256 mismatch for macOS runner ${version}: expected ${expected:-<none>}, got ${actual:-<none>}"
    fi
    as_ci mv "${tb}.part" "$tb"
  fi
  # One tarball stays in the cache: the JIT launcher extracts the NEWEST file here for every job.
  for f in "${dist}"/actions-runner-osx-arm64-*.tar.gz; do
    [ -e "$f" ] || continue
    [ "$f" = "$tb" ] || as_ci rm -f "$f"
  done
  if [ "$NO_REGISTER" = "1" ]; then
    # XACA-1442: JIT model. The tarball cache above is all the agent needs;
    # no persistent runner is extracted, registered or daemonized.
    log "macOS runner not registered (--no-register): tarball cached only, no runner daemon"
    return 0
  fi
  if [ ! -x "${MAC_RUNNER_DIR}/config.sh" ]; then
    as_ci tar xzf "$tb" -C "$MAC_RUNNER_DIR"
    log "extracted macOS runner into ${MAC_RUNNER_DIR}"
  fi
  if [ ! -f "${MAC_RUNNER_DIR}/.runner" ]; then
    [ -n "$TOKEN_FILE" ] || die "${MAC_RUNNER_NAME} is not registered and no registration token was given; re-run with --token-file"
    log "registering ${MAC_RUNNER_NAME}"
    # Token via stdin -> shell variable -> env of config.sh only. The PATH
    # given here is what config.sh records in .path for the service.
    as_ci /bin/bash -c '
      cd "$1" || exit 1
      IFS= read -r T || [ -n "${T:-}" ]
      T=$(printf "%s" "$T" | tr -d "\r")
      [ -n "$T" ] || { echo "empty token" >&2; exit 1; }
      ACTIONS_RUNNER_INPUT_TOKEN="$T" exec ./config.sh --unattended \
        --url "$2" --name "$3" --labels "$4" --work _work --replace
    ' _ "$MAC_RUNNER_DIR" "$REPO_URL" "$MAC_RUNNER_NAME" "$RUNNER_LABELS" <"$TOKEN_FILE"
  else
    log "${MAC_RUNNER_NAME}: already registered (.runner present) — not re-registering"
  fi
  # runsvc.sh is what the runner's own darwin svc.sh copies from bin/ and
  # points its launchd template at: it wraps RunnerService.js, which supervises
  # Runner.Listener, performs the self-update restart, and turns launchd's
  # SIGTERM into the listener's graceful SIGINT. run.sh would work but lacks
  # that supervisor. (Official template also sets ProcessType=Interactive and
  # SessionCreate; omitted — they target a login-session agent, not a daemon.)
  as_ci cp "${MAC_RUNNER_DIR}/bin/runsvc.sh" "${MAC_RUNNER_DIR}/runsvc.sh"
  as_ci chmod 755 "${MAC_RUNNER_DIR}/runsvc.sh"

  local changed=0 i
  if install_plist "$PLIST_MAC" plist_mac; then changed=1; log "wrote $PLIST_MAC"; fi
  ensure_daemon_loaded "$LABEL_MAC" "$PLIST_MAC" "$changed"
  i=0
  while ! pgrep -u "$CI_USER" -f 'Runner.Listener' >/dev/null 2>&1; do
    i=$((i + 1)); [ "$i" -le 12 ] || die "macOS Runner.Listener not running after 60 s; see ${LOG_DIR}/macos-runner.*.log"
    sleep 5
  done
  log "macOS runner listener is running"
}

# Candidate fleet-config.json on the invoking user's side. Echoes a path or "".
reporter_cfg_source() {
  local c
  if [ -n "$FLEET_CONFIG_SRC" ]; then echo "$FLEET_CONFIG_SRC"; return 0; fi
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    for c in "/Users/${SUDO_USER}/.aiteamforge/fleet-config.json" "/Users/${SUDO_USER}/.dev-team/fleet-config.json"; do
      if [ -f "$c" ]; then echo "$c"; return 0; fi
    done
  fi
  echo ""
}

# Write a MINIMAL fleet-config (centralServer.apiEndpoint + authToken only) to
# stdout (XACA-1422). Args: <source fleet-config or ""> <telemetry key file or
# ""> <existing ci-runner config>. The source's authToken (the FLEET token) is
# never read. authToken = the key file's content, else the existing authToken
# only when it is already an fct_ key; anything else is dropped. Files are read
# by python, never put in argv/env. Exit 0 = endpoint + key both present; else a
# bitmask on top of valid stdout: 2 = no key, 4 = no endpoint, 8 = a non-fct_
# token was dropped from the existing file. 1 = python error (no usable stdout).
reporter_cfg_generate() {
  "${PROVISION_PYTHON:-python3}" - "$1" "$2" "$3" <<'PY'
import json, re, sys
KEY = re.compile(r"fct_[A-Za-z0-9_-]{43}")
def cs_of(path):
    if not path:
        return {}
    try:
        with open(path) as f:
            d = json.load(f)
    except (OSError, ValueError):
        return {}
    cs = d.get("centralServer") if isinstance(d, dict) else None
    return cs if isinstance(cs, dict) else {}
src, keyfile, cur = sys.argv[1:4]
old = cs_of(cur)
ep = cs_of(src).get("apiEndpoint")
if not (isinstance(ep, str) and ep):
    ep = old.get("apiEndpoint")
tok, rc = None, 0
if keyfile:
    with open(keyfile) as f:
        line = f.readline().rstrip("\r\n")
    if not KEY.fullmatch(line):
        sys.exit(1)
    tok = line
else:
    t = old.get("authToken")
    if isinstance(t, str) and KEY.fullmatch(t):
        tok = t
    elif t:
        rc |= 8
cs = {}
if isinstance(ep, str) and ep:
    cs["apiEndpoint"] = ep
else:
    rc |= 4
if tok:
    cs["authToken"] = tok
else:
    rc |= 2
json.dump({"centralServer": cs}, sys.stdout, indent=2)
sys.stdout.write("\n")
sys.exit(rc)
PY
}

# Install file $1 to $2 (mode $3, owner $4, group $5) only when content
# differs. Returns 0 if it wrote, 1 if already identical.
install_if_changed() {
  local src="$1" dest="$2" mode="$3" owner="$4" group="$5"
  if [ -f "$dest" ] && cmp -s "$src" "$dest"; then return 1; fi
  install -m "$mode" -o "$owner" -g "$group" "$src" "$dest"
  return 0
}

stage_reporter() {
  local tmp src cfg_ok=0 pchanged=0
  [ -f "$REPORTER_SRC" ] || die "reporter source not found: ${REPORTER_SRC}"

  # 1. the script: root-owned, so a job running as ci-runner cannot edit what
  #    the daemon executes next minute.
  install -d -m 755 -o root -g wheel "$(dirname "$REPORTER_DEST")"
  if install_if_changed "$REPORTER_SRC" "$REPORTER_DEST" 755 root wheel; then
    log "installed ${REPORTER_DEST}"
  else
    log "${REPORTER_DEST} already current"
  fi

  # 2. URL + per-host telemetry key for ci-runner (mode 600, never in the
  #    plist). XACA-1422: the fleet token is never copied; see reporter_cfg_generate.
  install -d -m 700 -o "$CI_USER" -g "$CI_GROUP" "$REPORTER_CFG_DIR"
  src=$(reporter_cfg_source)
  [ -n "$src" ] && [ -f "$src" ] || src=""
  if [ -z "$src" ] && [ -z "$TELEMETRY_KEY_FILE" ] && [ ! -f "$REPORTER_CFG" ]; then
    warn "no fleet-config.json source (pass --fleet-config <path>) and no --telemetry-key-file; the reporter will load but cannot POST until ${REPORTER_CFG} exists"
  else
    tmp=$(mktemp /tmp/ci-runner-fleetcfg.XXXXXX)
    chmod 600 "$tmp"
    local grc=0
    reporter_cfg_generate "$src" "$TELEMETRY_KEY_FILE" "$REPORTER_CFG" >"$tmp" 2>/dev/null || grc=$?
    if [ "$grc" = "1" ]; then
      rm -f "$tmp"
      # An unreadable/odd existing file may still hold a fleet token: never leave it.
      [ ! -f "$REPORTER_CFG" ] || die "could not rewrite ${REPORTER_CFG}; refusing to leave a possible fleet token on this host"
      warn "could not build ${REPORTER_CFG}; not touching it"
    elif [ "$grc" = "6" ] && [ ! -f "$REPORTER_CFG" ]; then
      rm -f "$tmp"
      warn "${src:-no source} has no centralServer.apiEndpoint and no telemetry key was given; not creating ${REPORTER_CFG}"
    else
      if [ $((grc & 8)) -ne 0 ]; then
        warn "removed a non-per-host authToken from ${REPORTER_CFG}: the fleet-wide token must not live on this host (XACA-1422)"
      fi
      if [ $((grc & 4)) -ne 0 ]; then
        warn "no centralServer.apiEndpoint (pass --fleet-config <path>); the reporter cannot POST"
      fi
      if [ $((grc & 2)) -ne 0 ]; then
        warn "no per-host telemetry key in ${REPORTER_CFG}: the reporter will NOT report until this script is re-run with --telemetry-key-file <path> (mint: runbook section 11)"
      fi
      [ "$grc" != "0" ] || cfg_ok=1
      if install_if_changed "$tmp" "$REPORTER_CFG" 600 "$CI_USER" "$CI_GROUP"; then
        log "wrote ${REPORTER_CFG} (apiEndpoint${src:+ from ${src}}; telemetry key $([ -n "$TELEMETRY_KEY_FILE" ] && echo 'from --telemetry-key-file' || echo 'kept/absent'); mode 600)"
      else
        log "${REPORTER_CFG} already current"
      fi
      rm -f "$tmp"
    fi
  fi

  # 3. the daemon (System domain, like the runners). A script/config change
  #    needs no reload (every tick re-reads both); only a plist change does.
  if install_plist "$PLIST_REPORTER" plist_reporter; then pchanged=1; log "wrote $PLIST_REPORTER"; fi
  ensure_daemon_loaded "$LABEL_REPORTER" "$PLIST_REPORTER" "$pchanged"
  [ "$cfg_ok" = "1" ] || warn "reporter daemon loaded without a usable URL + telemetry key"
  return 0
}

# ── Fleet CI Pool agent stages (XACA-1442; run only under --with-agent) ───
# Install guest-side JIT scripts into the VM. Same stdin technique as
# stage_linux_runners: the file travels on stdin, never in argv.
stage_guest_jit() {
  local f
  if [ "$NO_LINUX" = "1" ]; then log "guest JIT scripts skipped (--no-linux)"; return 0; fi
  [ -f "$GUEST_JIT_SRC" ] || die "guest JIT script source not found: ${GUEST_JIT_SRC}"
  [ -f "$JOB_STARTED_SRC" ] || die "job-started hook source not found: ${JOB_STARTED_SRC}"
  log "guest JIT scripts: ${GUEST_JIT_DEST}, ${GUEST_JOB_STARTED_DEST}"
  guest sudo install -m 755 /dev/stdin "$GUEST_JIT_DEST" <"$GUEST_JIT_SRC"
  guest sudo install -m 755 /dev/stdin "$GUEST_JOB_STARTED_DEST" <"$JOB_STARTED_SRC"
  f=$(guest_sh "ls -l ${GUEST_JIT_DEST} ${GUEST_JOB_STARTED_DEST} | wc -l" | tr -d ' ')
  [ "$f" = "2" ] || die "guest JIT scripts not present after install"
}

# Install the macOS slot script + hook (root-owned: a job running as ci-runner
# must not be able to edit what the agent executes). Skipped under --no-macos.
stage_mac_jit() {
  if [ "$NO_MACOS" = "1" ]; then log "macOS JIT scripts skipped (--no-macos)"; return 0; fi
  [ -f "$MAC_JIT_SRC" ] || die "macOS JIT script source not found: ${MAC_JIT_SRC}"
  [ -f "$JOB_STARTED_SRC" ] || die "job-started hook source not found: ${JOB_STARTED_SRC}"
  install -d -m 755 -o root -g wheel "$(dirname "$MAC_JIT_DEST")"
  if install_if_changed "$MAC_JIT_SRC" "$MAC_JIT_DEST" 755 root wheel; then log "installed ${MAC_JIT_DEST}"; else log "${MAC_JIT_DEST} already current"; fi
  if install_if_changed "$JOB_STARTED_SRC" "$MAC_JOB_STARTED_DEST" 755 root wheel; then log "installed ${MAC_JOB_STARTED_DEST}"; else log "${MAC_JOB_STARTED_DEST} already current"; fi
}

# Server URL for agent.json: --server-url, else the ORIGIN (scheme://host[:port])
# of centralServer.apiEndpoint in the invoking user's fleet-config (the same
# source stage_reporter uses). Echoes the URL or "" when none can be derived.
agent_server_url() {
  local src
  if [ -n "$SERVER_URL" ]; then echo "$SERVER_URL"; return 0; fi
  src=$(reporter_cfg_source)
  if [ -z "$src" ] || [ ! -f "$src" ]; then echo ""; return 0; fi
  "${PROVISION_PYTHON:-python3}" - "$src" <<'PY' 2>/dev/null || true
import json, sys
from urllib.parse import urlsplit
with open(sys.argv[1]) as f:
    ep = (json.load(f).get("centralServer") or {}).get("apiEndpoint")
if isinstance(ep, str) and ep:
    u = urlsplit(ep)
    # Origin only. An endpoint carrying userinfo is refused (empty output): the
    # agent's validate_server_url would reject it and nothing would ever poll.
    if u.scheme and u.netloc and "@" not in u.netloc:
        sys.stdout.write("%s://%s\n" % (u.scheme, u.netloc))
PY
}

# agent.json body (no secrets). Every interpolated value is validated: HOST by
# the --host regex, VM_NAME by need_name, the URL by agent_url_ok, slots are ints;
# sendPauseMarker is a bare JSON boolean picked from a fixed pair (true/false), never from input.
agent_cfg_json() { # serverUrl
  local mac=1 pm=true lin="${JIT_SLOTS:-$LINUX_RUNNER_COUNT}" vm="$VM_NAME"
  if [ "$NO_MACOS" = "1" ]; then mac=0; fi
  if [ "$NO_LINUX" = "1" ]; then lin=0; vm=""; fi
  if [ "$SEND_PAUSE_MARKER" = "0" ]; then pm=false; fi
  printf '{"serverUrl": "%s", "machine": "%s", "vmName": "%s", "linuxSlots": %s, "macSlots": %s, "sendPauseMarker": %s}\n' \
    "$1" "$HOST" "$vm" "$lin" "$mac" "$pm"
}

stage_agent() {
  local url tmp pchanged=0 have_key=0 cfgchanged=0
  [ -f "$AGENT_SRC" ] || die "agent source not found: ${AGENT_SRC}"
  url=$(agent_server_url)
  [ -n "$url" ] || die "no agent server URL: pass --server-url https://... (or have centralServer.apiEndpoint in the invoking user's fleet-config)"
  agent_url_ok "$url" || die "agent server URL is not an acceptable https:// URL: ${url}"

  install -d -m 755 -o root -g wheel "$(dirname "$AGENT_DEST")" "$AGENT_CFG_DIR" "$AGENT_LOG_DIR"
  install -d -m 700 -o root -g wheel "$AGENT_STATE_DIR"
  if install_if_changed "$AGENT_SRC" "$AGENT_DEST" 755 root wheel; then log "installed ${AGENT_DEST}"; else log "${AGENT_DEST} already current"; fi

  tmp=$(mktemp /tmp/ci-pool-agent-cfg.XXXXXX)
  agent_cfg_json "$url" >"$tmp"
  if install_if_changed "$tmp" "$AGENT_CFG" 644 root wheel; then cfgchanged=1; log "wrote ${AGENT_CFG}"; else log "${AGENT_CFG} already current"; fi
  rm -f "$tmp"

  # Key: stdin redirect only (never argv), 0600 root:wheel, umask 077 so even
  # a temp file install creates is never group/world readable.
  if [ -n "$AGENT_KEY_FILE" ]; then
    ( umask 077; install -m 600 -o root -g wheel /dev/stdin "$AGENT_KEY" <"$AGENT_KEY_FILE" )
    log "installed agent key ${AGENT_KEY} (root:wheel 600)"
    have_key=1
  elif [ -f "$AGENT_KEY" ]; then
    log "no --agent-key-file; keeping existing ${AGENT_KEY}"
    have_key=1
  fi

  if install_plist "$PLIST_AGENT" plist_agent; then pchanged=1; log "wrote $PLIST_AGENT"; fi
  ensure_daemon_loaded "$LABEL_AGENT" "$PLIST_AGENT" "$pchanged"
  # XACA-1445-029: the agent reads agent.json once at startup. A changed config under an already
  # running daemon (not freshly loaded, not just bootout/bootstrapped) needs a restart to take effect.
  if [ "$cfgchanged" = "1" ] && [ "$LOADED_FRESH" = "0" ]; then
    log "agent config changed; kickstarting ${LABEL_AGENT} so it re-reads agent.json"
    launchctl kickstart -k "system/$LABEL_AGENT" || warn "kickstart $LABEL_AGENT returned non-zero"
  fi
  [ "$have_key" = "1" ] || warn "agent daemon loaded without a key; it cannot poll until ${AGENT_KEY} exists (re-run with --agent-key-file)"
  return 0
}

# ── Status ────────────────────────────────────────────────────────────────
do_status() {
  local rc=0 st nomac="$NO_MACOS"
  # --no-register (XACA-1442): no persistent macOS runner/daemon exists to check.
  if [ "$NO_REGISTER" = "1" ]; then nomac=1; fi
  log "== macOS daemons =="
  for l in "$LABEL_VM" "$LABEL_MAC"; do
    [ "$nomac" = "0" ] || [ "$l" != "$LABEL_MAC" ] || continue
    [ "$NO_LINUX" = "0" ] || [ "$l" != "$LABEL_VM" ] || continue
    st=$(daemon_state "$l"); log "  ${l}: ${st}"
  done
  # lima-vm job is run-once: loaded-idle is its healthy state. (--no-linux: no such daemon exists.)
  [ "$NO_LINUX" = "1" ] || [ "$(daemon_state "$LABEL_VM")" != "not-loaded" ] || rc=1
  if [ "$nomac" = "1" ]; then
    log "  macOS runner: not provisioned ($([ "$NO_MACOS" = "1" ] && echo --no-macos || echo --no-register))"
  else
    [ "$(daemon_state "$LABEL_MAC")" = "running" ] || rc=1
    if pgrep -u "$CI_USER" -f 'Runner.Listener' >/dev/null 2>&1; then
      log "  macOS Runner.Listener process: up"
    else
      log "  macOS Runner.Listener process: DOWN"; rc=1
    fi
  fi
  log "== CI telemetry reporter =="
  st=$(daemon_state "$LABEL_REPORTER"); log "  ${LABEL_REPORTER}: ${st}  (interval job: loaded-idle is healthy)"
  [ "$st" != "not-loaded" ] || rc=1
  if [ -f "$REPORTER_DEST" ]; then log "  script: ${REPORTER_DEST}"; else log "  script MISSING: ${REPORTER_DEST}"; rc=1; fi
  if [ -f "$REPORTER_CFG" ]; then log "  credentials: ${REPORTER_CFG} present"; else log "  credentials MISSING: ${REPORTER_CFG}"; rc=1; fi
  log "  last exit: $(launchctl print "system/${LABEL_REPORTER}" 2>/dev/null | sed -n 's/^[[:space:]]*last exit code = //p' | awk 'NR==1')"
  if [ -e "$PLIST_RECYCLE" ]; then   # informational only: never changes the exit code
    log "== recycle schedule (XACA-1708-005) =="
    log "  ${LABEL_RECYCLE}: $(daemon_state "$LABEL_RECYCLE")  (interval job: loaded-idle is healthy)"
  fi
  if [ "$WITH_AGENT" = "1" ]; then
    log "== CI pool agent (XACA-1442) =="
    st=$(daemon_state "$LABEL_AGENT"); log "  ${LABEL_AGENT}: ${st}  (KeepAlive: running is healthy)"
    [ "$st" = "running" ] || rc=1
    if [ -f "$AGENT_DEST" ]; then log "  script: ${AGENT_DEST}"; else log "  script MISSING: ${AGENT_DEST}"; rc=1; fi
    if [ -f "$AGENT_CFG" ]; then log "  config: ${AGENT_CFG} present"; else log "  config MISSING: ${AGENT_CFG}"; rc=1; fi
    if [ -f "$AGENT_KEY" ]; then log "  key: ${AGENT_KEY} present (value never shown)"; else log "  key MISSING: ${AGENT_KEY}"; rc=1; fi
  fi
  if [ "$NO_LINUX" = "1" ]; then
    log "== Linux VM =="
    log "  not provisioned (--no-linux)"
    log "GitHub-side view:  gh api repos/DoubleNode/dev-team/actions/runners --jq '.runners[]|[.name,.status,([.labels[].name]|join(\",\"))]|@tsv'"
    return "$rc"
  fi
  log "== Linux VM ${VM_NAME} =="
  if ! can_as_ci; then
    # The Linux side was never checked, so "0 = everything up" would be a
    # false green. 2 = macOS side healthy, Linux side unverified.
    log "  NOT CHECKED (no sudo): VM and Linux runners unverified — re-run with sudo"
    [ "$rc" -ne 0 ] || rc=2
    return "$rc"
  fi
  st=$(vm_state); log "  VM state: ${st}"
  if [ "$st" = "Running" ]; then
    local nmounts
    nmounts=$(guest_sh 'mount | grep -Eic "virtiofs|9p|sshfs" || true' | tr -d ' ')
    log "  guest mounts of host shares: ${nmounts}  (want 0)"
    # A host share in the guest breaks the isolation boundary: unhealthy.
    # Anything unparseable is unhealthy too, never a silent pass.
    [ "$nmounts" = "0" ] || { log "  ISOLATION BROKEN: host share(s) mounted in guest"; rc=1; }
    log "  runner services in guest:"
    guest_sh "systemctl list-units --type=service --no-legend --plain 'actions.runner.*' | awk '{print \"    \" \$1 \" \" \$3 \"/\" \$4}'"
    local active
    active=$(guest_sh "systemctl list-units --type=service --no-legend --plain --state=active 'actions.runner.*' | wc -l" | tr -d ' ')
    [ "$NO_REGISTER" = "1" ] || [ "$active" -ge "$LINUX_RUNNER_COUNT" ] || { log "  expected ${LINUX_RUNNER_COUNT} active runner services, saw ${active}"; rc=1; }
  else
    rc=1
  fi
  log "GitHub-side view:  gh api repos/DoubleNode/dev-team/actions/runners --jq '.runners[]|[.name,.status,([.labels[].name]|join(\",\"))]|@tsv'"
  return "$rc"
}

# XACA-1443-016: every payload file this run will install must exist BEFORE anything changes (the user, the VM,
# the daemons). A missing file used to surface only at install time, after create-ci-runner-user.sh had run.
payload_preflight() {
  local f missing="" need="$REPORTER_SRC"
  if [ "$WITH_AGENT" = "1" ]; then
    need="$need $AGENT_SRC $JOB_STARTED_SRC"
    [ "$NO_LINUX" = "1" ] || need="$need $GUEST_JIT_SRC"
    [ "$NO_MACOS" = "1" ] || need="$need $MAC_JIT_SRC"
  fi
  for f in $need; do [ -f "$f" ] || missing="${missing} ${f}"; done
  [ -z "$missing" ] || die "client payload missing:${missing} (payload dir: ${_PH_CLIENT}). The shipped bundle carries a client/ dir beside this script; run: aiteamforge upgrade. Nothing was changed."
}

# The recycle part of --dry-run; also the whole preview of --refresh-recycle-only --dry-run.
plan_recycle() {
  if recycle_enabled; then
    local rlint
    plan "recycle (XACA-1708-005): install ci-host.sh + provision-host.sh + lib/ci-host-lib.sh -> ${RECYCLE_RUNTIME_DIR}/ (root:wheel 755; sources $([ -f "${_PH_DIR}/ci-host.sh" ] && [ -f "${_PH_DIR}/lib/ci-host-lib.sh" ] && echo present || echo 'MISSING: a real run would REFUSE'))"
    plan "  would: write ${PLIST_RECYCLE} ($([ -f "$PLIST_RECYCLE" ] && echo exists || echo absent)); daemon $(daemon_state "$LABEL_RECYCLE"); root, StartInterval $((RECYCLE_EVERY_HOURS * 3600)) (every ${RECYCLE_EVERY_HOURS} h), RunAtLoad false, runs: ci-host.sh recycle --host ${HOST} --if-idle --min-uptime $((RECYCLE_MIN_UPTIME_HOURS * 3600)) --pressure-min-uptime $((RECYCLE_PRESSURE_MIN_UPTIME_HOURS * 3600)); logs ${RECYCLE_LOG_DIR}"
    rlint=$(mktemp /tmp/ci-runner-dryrun.XXXXXX)
    plist_recycle >"$rlint"
    if plutil -lint "$rlint" >/dev/null; then plan "plist_recycle: generated plist passes plutil -lint"; else plan "plist_recycle: plist LINT FAILED"; fi
    rm -f "$rlint"
  elif [ "$NO_LINUX" = "1" ]; then
    plan "recycle: SKIPPED (--no-linux): no VM to recycle"
  else
    plan "recycle: DISABLED (--no-recycle-schedule): would remove ${PLIST_RECYCLE} ($([ -f "$PLIST_RECYCLE" ] && echo 'exists, would be booted out and deleted' || echo 'absent, nothing to do'))"
  fi
}

do_dry_run() {
  local st i linux_names="" linux_idx=""
  i=1
  while [ "$i" -le "$LINUX_RUNNER_COUNT" ]; do
    linux_names="${linux_names:+${linux_names}, }${HOST}-linux-${i}"
    linux_idx="${linux_idx:+${linux_idx},}${i}"
    i=$((i + 1))
  done
  plan "preflight: macOS arm64, user ${CI_USER} exists: $(id -u "$CI_USER" >/dev/null 2>&1 && echo yes || echo 'NO (run create-ci-runner-user.sh first)'); $([ "$NO_LINUX" = "1" ] && echo 'no Linux side (--no-linux)' || echo "limactl at ${LIMACTL}: $([ -x "$LIMACTL" ] && echo yes || echo NO)")"
  if [ -n "$TOKEN_FILE" ]; then plan "token file ${TOKEN_FILE}: $([ -s "$TOKEN_FILE" ] && echo present || echo MISSING) (would be deleted on exit)"; else plan "token file: none given (fine when every runner is already registered; required to register a missing one)"; fi
  plan "resolve actions/runner: \$RUNNER_VERSION, else GitHub latest + its published sha256 (no credentials); if GitHub cannot be asked: keep the staged runner, else the PINNED fallback in runner-pin.conf (announced, sha256-verified); refuse if nothing can be verified. Would use: $( if resolve_runner_try; then echo "${VERSION} (${RUNNER_SOURCE})${CI_RUNNER_NOTICE:+ - NOTICE: ${CI_RUNNER_NOTICE}}"; else echo "REFUSED: ${CI_RUNNER_WHY}"; fi )"
  if [ "$NO_LINUX" = "1" ]; then
    plan "Linux: SKIPPED (--no-linux): no Lima VM, no ${LABEL_VM} daemon, no guest packages or runners"
  else
    st=$(vm_state)
    plan "VM ${VM_NAME}: current state ${st}$([ "$st" = unknown ] && echo ' (needs sudo to read)')"
    plan "  would: if absent, limactl create ${VM_NAME} --mount-none (vz, ${VM_CPUS} CPU / ${VM_MEMORY} / ${VM_DISK}, containerd off)"
    plan "  would: write ${PLIST_VM} ($([ -f "$PLIST_VM" ] && echo exists || echo absent)); daemon $(daemon_state "$LABEL_VM"); load it, wait Running, hold 60 s if freshly loaded"
    plan "  would: verify 0 host mounts in config and in guest (virtiofs/9p/sshfs)"
    # The package list lives only in the guest script (single copy, pinned by the
    # XACA-1386 parity check), so read it from there rather than restating it.
    plan "guest: apt baseline $(guest_baseline_script | sed -n 's/^PKGS="\(.*\)"$/\1/p') (skips if present); user runner + /etc/sudoers.d/90-runner"
    plan "guest: workspace-gc (XACA-1537): install ${GC_SRC##*/} -> ${GUEST_GC_DEST} (root:root 755, only if it differs; source $([ -f "$GC_SRC" ] && echo present || echo 'MISSING: BLOCKING, a real run would REFUSE (fail closed, bundle incomplete; run: aiteamforge upgrade)')); systemd drop-in xaca-1537-workspace-gc.conf (ACTIONS_RUNNER_HOOK_JOB_STARTED=${GUEST_GC_DEST}) on the persistent units of /opt/actions-runner-{${linux_idx}} only, never the JIT slots; daemon-reload; restart a unit ONLY if its runner is idle, else leave it and report PENDING-RESTART"
    plan "guest: ${linux_names} in /opt/actions-runner-{${linux_idx}}: download+sha256 verify, installdependencies.sh, config.sh --labels ${RUNNER_LABELS} (skip if .runner exists), svc.sh install/start"
  fi
  if [ "$NO_MACOS" = "1" ]; then
    plan "macOS: SKIPPED (--no-macos): no macOS runner, no ${LABEL_MAC} daemon"
  else
    plan "macOS: ${MAC_RUNNER_NAME} in ${MAC_RUNNER_DIR} (osx-arm64), labels ${RUNNER_LABELS} (+ self-hosted,macOS,ARM64); logs ${LOG_DIR}"
    plan "  would: write ${PLIST_MAC} ($([ -f "$PLIST_MAC" ] && echo exists || echo absent)); daemon $(daemon_state "$LABEL_MAC"); runs runsvc.sh, KeepAlive"
  fi
  plan "reporter: install ${REPORTER_SRC##*/} -> ${REPORTER_DEST} (root, 755: $([ -f "$REPORTER_DEST" ] && echo exists || echo absent)); minimal fleet-config -> ${REPORTER_CFG} (600, ci-runner: $([ -f "$REPORTER_CFG" ] && echo exists || echo absent)); apiEndpoint source: ${FLEET_CONFIG_SRC:-\$SUDO_USER default} (its authToken is never copied)"
  local tk="none given (keeps an existing fct_ key, otherwise the reporter gets NO key)" tkc=0
  if [ -n "$TELEMETRY_KEY_FILE" ]; then
    telemetry_key_check "$TELEMETRY_KEY_FILE" || tkc=$?
    case "$tkc" in
      0) tk="${TELEMETRY_KEY_FILE}: present, fct_ shape OK (value not shown; would be deleted on exit)" ;;
      *) tk="${TELEMETRY_KEY_FILE}: MISSING or unreadable" ;;
    esac
  fi
  plan "  would: telemetry key -> ${REPORTER_CFG} authToken (600, never argv): ${tk}"
  plan "  would: write ${PLIST_REPORTER} ($([ -f "$PLIST_REPORTER" ] && echo exists || echo absent)); daemon $(daemon_state "$LABEL_REPORTER"); StartInterval ${REPORTER_INTERVAL}, CI_RUNNER_MACHINE=${REPORTER_MACHINE}"
  local f lint
  lint=$(mktemp /tmp/ci-runner-dryrun.XXXXXX)
  for f in plist_vm plist_mac plist_reporter; do
    [ "$NO_MACOS" = "0" ] || [ "$f" != "plist_mac" ] || continue
    [ "$NO_LINUX" = "0" ] || [ "$f" != "plist_vm" ] || continue
    "$f" >"$lint"
    if plutil -lint "$lint" >/dev/null; then plan "${f}: generated plist passes plutil -lint"; else plan "${f}: plist LINT FAILED"; fi
  done
  rm -f "$lint"
  if [ "$NO_REGISTER" = "1" ]; then
    plan "--no-register: register NO runner (no token needed): guest runner scripts/tarball cache only, no macOS runner extract/daemon; reporter reports no macOS runner"
    [ "$NO_LINUX" != "1" ] || plan "--no-register with --no-linux: macOS tarball cache only; reporter reports neither a VM nor a Linux runner"
  fi
  if [ "$WITH_AGENT" = "1" ]; then
    local k="none given (keeps an existing ${AGENT_KEY})" kc=0 url alint
    if [ -n "$AGENT_KEY_FILE" ]; then
      agent_key_check "$AGENT_KEY_FILE" || kc=$?
      case "$kc" in
        0) k="${AGENT_KEY_FILE}: present, fcp_ prefix OK (value not shown; would be deleted on exit)" ;;
        *) k="${AGENT_KEY_FILE}: MISSING or unreadable" ;;
      esac
    fi
    url=$(agent_server_url)
    plan "agent (XACA-1442): install ${AGENT_SRC##*/} -> ${AGENT_DEST} (root, 755: $([ -f "$AGENT_DEST" ] && echo exists || echo absent)); runs as ROOT (no UserName)"
    plan "  would: write ${AGENT_CFG} (root:wheel 644): serverUrl ${url:-<UNRESOLVED: pass --server-url>}, machine ${HOST}, vmName $([ "$NO_LINUX" = "1" ] && echo '' || echo "$VM_NAME"), linuxSlots $([ "$NO_LINUX" = "1" ] && echo 0 || echo "${JIT_SLOTS:-$LINUX_RUNNER_COUNT}"), macSlots $([ "$NO_MACOS" = "1" ] && echo 0 || echo 1), sendPauseMarker $([ "$SEND_PAUSE_MARKER" = "0" ] && echo false || echo true)"
    if [ -n "$JIT_SLOTS" ] && [ "$NO_LINUX" != "1" ] && [ "$JIT_SLOTS" != "$LINUX_RUNNER_COUNT" ]; then
      plan "  JIT slots ${JIT_SLOTS} independent of ${LINUX_RUNNER_COUNT} persistent runners (--jit-slots sets agent linuxSlots only; runner registration still follows --linux-count)"
    fi
    plan "  would: key -> ${AGENT_KEY} (root:wheel 600, via stdin, never argv): ${k}"
    plan "  would: $([ "$NO_LINUX" = "1" ] && echo 'guest JIT scripts SKIPPED (--no-linux)' || echo "guest ${GUEST_JIT_DEST} + ${GUEST_JOB_STARTED_DEST}"); $([ "$NO_MACOS" = "1" ] && echo 'macOS JIT scripts SKIPPED (--no-macos)' || echo "host ${MAC_JIT_DEST} + ${MAC_JOB_STARTED_DEST}")"
    plan "  would: write ${PLIST_AGENT} ($([ -f "$PLIST_AGENT" ] && echo exists || echo absent)); daemon $(daemon_state "$LABEL_AGENT"); KeepAlive, state ${AGENT_STATE_DIR}, logs ${AGENT_LOG_DIR}"
    alint=$(mktemp /tmp/ci-runner-dryrun.XXXXXX)
    plist_agent >"$alint"
    if plutil -lint "$alint" >/dev/null; then plan "plist_agent: generated plist passes plutil -lint"; else plan "plist_agent: plist LINT FAILED"; fi
    rm -f "$alint"
  fi
  plan_recycle
  plan "finish: print status; delete ${TOKEN_FILE:-<token file>}"
}

# ── Provision manifest (XACA-1443-013/-015) ───────────────────────────────
# After a COMPLETE provision, record what was installed from which bundle file (sha256) in a root-owned,
# world-readable manifest next to the pause markers. `aiteamforge ci` (a plain user, no sudo) compares it with
# the keg to tell an enabled host that `brew upgrade` left behind. The format and the comparison live in
# lib/ci-provision-version.sh (one copy, shared with the CLI). A manifest is all-or-nothing: if any entry
# cannot be hashed, none is written (a partial one would hide drift), and the host keeps reading as behind.
_PH_SELF="${BASH_SOURCE[0]:-$0}"
write_provision_manifest() {
  local lib="${_PH_DIR}/lib/ci-provision-version.sh" tmp ok=1 ts
  if [ ! -r "$lib" ]; then
    warn "provision manifest NOT written: ${lib} is missing; 'aiteamforge ci' will keep reporting this host as behind"
    return 0
  fi
  # shellcheck source=/dev/null
  . "$lib"
  ci_provision_entry_reset
  ci_provision_entry step provision-host.sh - "$_PH_SELF" || ok=0
  if [ -f "${_PH_DIR}/create-ci-runner-user.sh" ]; then
    ci_provision_entry step create-ci-runner-user.sh - "${_PH_DIR}/create-ci-runner-user.sh" || ok=0
  fi
  ci_provision_entry libexec client/ci-runner-reporter.sh "$REPORTER_DEST" "$REPORTER_SRC" || ok=0
  if [ "$WITH_AGENT" = "1" ]; then
    ci_provision_entry libexec client/ci-pool-agent.py "$AGENT_DEST" "$AGENT_SRC" || ok=0
    if [ "$NO_LINUX" != "1" ]; then
      ci_provision_entry guest client/ci-runner-jit-guest.sh "$GUEST_JIT_DEST" "$GUEST_JIT_SRC" || ok=0
      ci_provision_entry guest client/ci-runner-job-started.sh "$GUEST_JOB_STARTED_DEST" "$JOB_STARTED_SRC" || ok=0
    fi
    if [ "$NO_MACOS" != "1" ]; then
      ci_provision_entry libexec client/ci-runner-jit-macos.sh "$MAC_JIT_DEST" "$MAC_JIT_SRC" || ok=0
      ci_provision_entry libexec client/ci-runner-job-started.sh "$MAC_JOB_STARTED_DEST" "$JOB_STARTED_SRC" || ok=0
    fi
  fi
  # XACA-1443-014: the staged actions/runner. R lines are part of provision_version; runner_checked_at is not.
  if [ "$NO_LINUX" != "1" ]; then
    ci_provision_runner_entry linux-arm64 "$VERSION" "$RUNNER_SHA_LINUX" "$RUNNER_SOURCE" || ok=0
  fi
  if [ "$NO_MACOS" != "1" ]; then
    ci_provision_runner_entry osx-arm64 "$VERSION" "$RUNNER_SHA_OSX" "$RUNNER_SOURCE" || ok=0
  fi
  # XACA-1537-003: only when the source ships in this bundle (see GC_SRC); recorded so a changed hook shows as guest: drift.
  if [ "$NO_LINUX" != "1" ] && [ -f "$GC_SRC" ]; then
    ci_provision_entry guest client/ci-runner-workspace-gc.sh "$GUEST_GC_DEST" "$GC_SRC" || ok=0
  fi
  CI_PM_RUNNER_CHECKED_AT_W="$RUNNER_CHECKED_AT"
  if [ "$ok" != "1" ]; then
    warn "provision manifest NOT written: a bundle file could not be hashed; 'aiteamforge ci' will keep reporting this host as behind"
    return 0
  fi
  # The dir is shared with the XACA-1440 pause markers, whose writer (ci-host.sh) expects root:admin 0775.
  [ -d "$MANIFEST_DIR" ] || install -d -m 0775 -o root -g admin "$MANIFEST_DIR"
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  tmp=$(mktemp /tmp/ci-provision-manifest.XXXXXX)
  if ! ci_provision_manifest_render "$NAME_KEY" "$ts" >"$tmp"; then
    command rm -f "$tmp"; warn "provision manifest NOT written (render failed)"; return 0
  fi
  install -m 644 -o root -g wheel "$tmp" "$(ci_provision_manifest_path "$NAME_KEY")"
  command rm -f "$tmp"
  log "recorded provision version $(awk -F= '$1=="provision_version"{print $2;exit}' "$(ci_provision_manifest_path "$NAME_KEY")") in $(ci_provision_manifest_path "$NAME_KEY")"
}

# ── --refresh-recycle-only (XACA-2079-003) ────────────────────────────────
# See DEPLOY PATH in "RECYCLE SCHEDULE". Converges the recycle daemon and nothing else.
# 0 when launchd has the recycle label DISABLED (`launchctl disable`; survives reboots, and bootstrap then
# fails). Captured, not piped into grep -q, so pipefail/SIGPIPE cannot flip the answer.
recycle_label_disabled() {
  local out
  out="$(launchctl print-disabled system 2>/dev/null || true)"
  case "$out" in *"\"${LABEL_RECYCLE}\" => disabled"*|*"\"${LABEL_RECYCLE}\" => true"*) return 0 ;; esac
  return 1
}

do_refresh_recycle() {
  local vm_plist_state="present" dis_note=""
  [ -f "$PLIST_VM" ] || vm_plist_state="ABSENT"
  if recycle_enabled && recycle_label_disabled; then
    dis_note="${LABEL_RECYCLE} is DISABLED in launchd (someone ran launchctl disable). Re-enable it deliberately first: sudo launchctl enable system/${LABEL_RECYCLE}"
  fi
  if [ "$MODE" = "dry-run" ]; then
    plan "refresh-recycle-only: host ${HOST} (naming key ${NAME_KEY}); VM daemon plist ${PLIST_VM}: ${vm_plist_state}$([ "$vm_plist_state" = present ] || echo ' -> a real run would REFUSE (wrong --host / --legacy-names for this host?)')"
    plan "refresh-recycle-only: recycle daemon ${LABEL_RECYCLE} is $(daemon_state "$LABEL_RECYCLE")$([ "$(daemon_state "$LABEL_RECYCLE")" != running ] || echo ' -> a real run would REFUSE until it finishes')"
    [ -z "$dis_note" ] || plan "refresh-recycle-only: a real run would REFUSE: ${dis_note}"
    plan_recycle
    plan "refresh-recycle-only: nothing else (VM, runners, reporter, agent, provision manifest) would be touched"
    return 0
  fi
  [ "$(uname -s)" = "Darwin" ] || die "macOS only"
  [ "$(id -u)" -eq 0 ] || die "run under sudo"
  [ -f "$PLIST_VM" ] || die "--refresh-recycle-only: ${PLIST_VM} not found, so this host was not provisioned as --host ${HOST}$([ "$LEGACY_NAMES" = 1 ] && echo ' --legacy-names'). Re-run with the flags it was provisioned with. Nothing was changed."
  [ -z "$dis_note" ] || die "--refresh-recycle-only: ${dis_note}, then re-run. Nothing was changed."
  # A changed plist boots the daemon out; doing that mid-recycle would kill ci-host.sh between stop and start.
  if [ "$(daemon_state "$LABEL_RECYCLE")" = "running" ]; then
    echo "provision-host.sh: ${LABEL_RECYCLE} is running a recycle right now. Nothing was changed; retry in a few minutes." >&2
    exit 3
  fi
  cd /
  stage_recycle   # the ONLY stage this mode runs (the main flow's call is below)
  log "refresh-recycle-only: ${LABEL_RECYCLE} $(daemon_state "$LABEL_RECYCLE"); nothing else was touched (no provision manifest written)"
}

# ── Main ──────────────────────────────────────────────────────────────────
# Test seam: `PROVISION_SOURCE_ONLY=1 source provision-host.sh --host <h>`
# defines the functions/constants without running anything.
if [ "${PROVISION_SOURCE_ONLY:-}" = "1" ]; then return 0 2>/dev/null || exit 0; fi

if [ "$REFRESH_RECYCLE_ONLY" = "1" ]; then do_refresh_recycle; exit 0; fi

case "$MODE" in
  status)  do_status; exit $? ;;
  dry-run) do_dry_run; exit 0 ;;
esac

[ "$MODE" = "baseline-only" ] || payload_preflight
[ "$(uname -s)" = "Darwin" ] || die "macOS only"
[ "$(uname -m)" = "arm64" ] || die "Apple Silicon only"
[ "$NO_LINUX" = "1" ] || [ -x "$LIMACTL" ] || die "limactl not found at ${LIMACTL}"
id "$CI_USER" >/dev/null 2>&1 || die "user ${CI_USER} missing; run create-ci-runner-user.sh first"

REGISTER=1
if [ "$MODE" = "baseline-only" ]; then
  REGISTER=0
else
  [ "$(id -u)" -eq 0 ] || die "run under sudo"
  # XACA-1443-015: `ci refresh` re-provisions an ENABLED host. A running pool job must not be disturbed
  # (a changed plist boots the daemon out and back in), so refuse BEFORE anything is touched, and before
  # the key-file trap below is armed (a refused run leaves its key files alone). Same test and the same
  # fail-closed reading as teardown-host.sh: an unreadable slots.json counts as busy.
  if [ "$REFUSE_IF_BUSY" = "1" ] && [ -e "${AGENT_STATE_DIR}/slots.json" ]; then
    _busy=0
    if [ ! -r "${AGENT_STATE_DIR}/slots.json" ]; then _busy=1
    elif grep -Eq '"state": ?"(starting|busy|cleaning)"' "${AGENT_STATE_DIR}/slots.json" 2>/dev/null; then _busy=1; fi
    if [ "$_busy" = "1" ]; then
      echo "provision-host.sh: a pool job is running (or ${AGENT_STATE_DIR}/slots.json is unreadable). Nothing was changed." >&2
      echo "Wait for it to finish, or run without --refuse-if-busy (a changed daemon plist restarts that daemon)." >&2
      exit 3
    fi
  fi
  # Shape of the agent / telemetry key files already enforced (rc 2) at flag
  # validation, before anything ran. Resolve before cd /; delete on ANY exit
  # from here on, like --token-file. A REFUSED file never gets this far.
  case "$AGENT_KEY_FILE" in ''|/*) ;; *) AGENT_KEY_FILE="$(pwd)/${AGENT_KEY_FILE}" ;; esac
  case "$TELEMETRY_KEY_FILE" in ''|/*) ;; *) TELEMETRY_KEY_FILE="$(pwd)/${TELEMETRY_KEY_FILE}" ;; esac
  cleanup_sources() { rm -f "${TOKEN_FILE:-}" ${AGENT_KEY_FILE:+"$AGENT_KEY_FILE"} ${TELEMETRY_KEY_FILE:+"$TELEMETRY_KEY_FILE"}; log "token/key source files removed"; }
  if [ -n "$AGENT_KEY_FILE" ] || [ -n "$TELEMETRY_KEY_FILE" ]; then trap cleanup_sources EXIT; fi
  if [ "$NO_REGISTER" = "1" ]; then
    # XACA-1442 JIT model: nothing is registered, so no token is needed.
    REGISTER=0
    log "--no-register: no runner will be registered; VM, baseline, runner cache, reporter only"
  elif [ -n "$TOKEN_FILE" ]; then
    [ -f "$TOKEN_FILE" ] || die "token file not found: ${TOKEN_FILE}"
    # Resolve before cd / so the path stays valid; delete on ANY exit.
    case "$TOKEN_FILE" in /*) ;; *) TOKEN_FILE="$(pwd)/${TOKEN_FILE}" ;; esac
    # (the agent/telemetry key sources, when given, are deleted by this same trap)
    trap cleanup_sources EXIT
    [ -s "$TOKEN_FILE" ] || die "token file is empty"
  else
    # Converge-only: a token is needed only to register a missing runner.
    # Fail fast on the cases readable without booting the VM; an unregistered
    # Linux runner inside an existing VM fails later with the same advice.
    [ "$NO_MACOS" = "1" ] || [ -f "${MAC_RUNNER_DIR}/.runner" ] || die "${MAC_RUNNER_NAME} is not registered; a registration token is required (--token-file)"
    [ "$NO_LINUX" = "1" ] || [ "$(vm_state)" != "absent" ] || die "VM ${VM_NAME} does not exist; a fresh provision needs --token-file"
    log "no --token-file: converging existing runners only (nothing will be registered)"
  fi
fi
# ci-runner may not be able to read the invoker's cwd; limactl/sudo dislike that.
cd /

resolve_runner

# launchd will not create StandardOutPath's directory; the VM daemon needs it first.
if [ "$MODE" != "baseline-only" ]; then as_ci mkdir -p "$LOG_DIR"; fi

stage_vm
stage_vm_running
check_no_host_mounts
stage_guest_baseline
stage_linux_runners "$VERSION" "$REGISTER"
if [ "$MODE" != "baseline-only" ]; then
  stage_guest_workspace_gc
  stage_macos_runner "$VERSION"
  stage_reporter
  if [ "$WITH_AGENT" = "1" ]; then
    stage_guest_jit
    stage_mac_jit
    stage_agent
  fi
  stage_recycle
  log "provisioning complete; status:"
  do_status || warn "status reports something not up — see above"
  write_provision_manifest
fi
log "done"
