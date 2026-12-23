#!/usr/bin/env bash
# kb-host-helper.sh — build, install and probe the AITeamForge Host Helper app
# (XACA-2110).
#
# WHY THIS EXISTS
#   macOS privacy (TCC) decides "may this process read iCloud Drive / use Full
#   Disk Access?" by the process's RESPONSIBLE process, not the process itself.
#   A team tmux server started from iTerm2 is attributed to iTerm2, so iTerm2's
#   grants apply. A team tmux server started by the com.aiteamforge.host-ready
#   LaunchAgent at login (kb-host-ready.sh restore) is attributed to NOTHING
#   but itself (/opt/homebrew/bin/tmux), so no grant applies and every read
#   under ~/Library/Mobile Documents/com~apple~CloudDocs fails with EPERM.
#   That broke Team Transfer intake after every reboot (reported 2026-12-17).
#
#   The fix: kb-host-ready.sh starts each team through this small app, launched
#   with `open`, so LaunchServices makes the app the responsible process for
#   everything it spawns, including the tmux server the startup script forks.
#   The user grants Full Disk Access to THIS app once. Never grant it to
#   /bin/bash or tmux: that would hand every script on the machine the grant.
#
# MEASURED (ai-sol, macOS 27.3, 2026-12-17, XACA-2110-001):
#   * A tmux server forked by an `open -g -n` launched, ad-hoc-signed app is
#     attributed to the app (responsibility_get_pid_responsible_for_pid).
#     Windows created later in that server inherit the attribution too.
#   * The attribution does NOT survive the app exiting: the server reverts to
#     being responsible for itself. So the helper STAYS ALIVE while the tmux
#     server it started is alive (--hold-socket), then exits. One small idle
#     process per restored team.
#
# THE GRANT IS PINNED TO THE BINARY
#   The app is ad-hoc signed, so its TCC grant is keyed to its code hash. Any
#   rebuild produces a different hash and silently voids the grant. `install`
#   therefore rebuilds ONLY when the embedded source (below) changes; the
#   installed bundle records the source hash in Info.plist (AITFSourceHash).
#   A compiler upgrade alone never triggers a rebuild. After any rebuild the
#   user must grant Full Disk Access again (runbook: docs/host-ready-runbook.md).
#
# USAGE
#   kb-host-helper.sh install [--force]   Build (needs Xcode Command Line Tools'
#                                          clang) and install at the fixed path,
#                                          only if the source changed.
#   kb-host-helper.sh build [--out DIR]   Build the bundle into DIR without
#                                          installing (default: a temp dir).
#   kb-host-helper.sh status [--quiet]    Installed? Current? Signature valid?
#   kb-host-helper.sh probe [PATH]        Launch the installed app (via open) and
#                                          have IT list PATH (default: iCloud
#                                          Drive). Reports a denial as a denial,
#                                          never as "empty".
#   kb-host-helper.sh responsible PID...  Print "<pid> <responsible-pid> <comm>"
#                                          for each pid (no TCC needed).
#   kb-host-helper.sh path                Print the fixed app path.
#   kb-host-helper.sh source-hash         Print the embedded source's hash.
#
# EXIT CODES
#   install/build : 0 ok (or already current), 1 build/sign failed, 2 usage.
#   status        : 0 installed and current, 1 missing, stale or invalid.
#   probe         : 0 readable, 1 DENIED (EPERM/EACCES only: the grant is what is
#                   missing), 3 UNAVAILABLE: no verdict on the grant (no such
#                   folder, another read error, a refused path, app missing, no
#                   GUI session, timeout). A timeout usually
#                   means macOS is showing a consent prompt for the helper; the
#                   probe can therefore put a dialog on screen, so nothing runs
#                   it automatically (kb-host-ready.sh check/status do not).
#   responsible   : 0, or 1 if the helper binary is missing.
#
# ENV (tests / overrides)
#   AITF_HOST_HELPER_APP   app bundle path (default ~/Applications/AITeamForgeHostHelper.app)
#   AITF_HOST_HELPER_HOME / _PATH / _RESULT_DIR / _PROBE_ROOT  build-time
#                          values for the startup script's HOME and PATH, the
#                          only --result directory and the only --probe tree
#                          (defaults: $HOME, the LaunchAgent PATH,
#                          <state dir>/host-helper, iCloud Drive). Changing any
#                          of them means a rebuild and a re-grant.
#   AITF_HOST_HELPER_ALLOWED_DIR  the only directory whose <team>-startup.sh
#                          the helper will run, baked in at build time (default
#                          $KB_HOST_READY_WORKING_DIR, else $AITEAMFORGE_DIR, else
#                          ~/dev-team). Changing it means a rebuild and a re-grant.
#   AITF_HOST_HELPER_CC    C compiler (default: clang, then cc)
#   AITF_HOST_HELPER_OPEN  the `open` binary (default: open)
#   AITF_HOST_HELPER_PROBE_TIMEOUT  seconds (default 15)
#
# Runs under macOS's /bin/bash 3.2: no declare -A, no mapfile, no ${x^^}.
# XACA-2110

set -uo pipefail

AITF_HOST_HELPER_APP="${AITF_HOST_HELPER_APP:-$HOME/Applications/AITeamForgeHostHelper.app}"
AITF_HOST_HELPER_OPEN="${AITF_HOST_HELPER_OPEN:-open}"
AITF_HOST_HELPER_PROBE_TIMEOUT="${AITF_HOST_HELPER_PROBE_TIMEOUT:-15}"
HELPER_BUNDLE_ID="com.aiteamforge.host-helper"
HELPER_EXE="aitf-host-helper"
# This script's own absolute path, shell-quoted, for the commands it tells the
# user to run: it is not on PATH, and its directory may contain spaces.
SELF_CMD="$(printf '%q' "$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")")"

# helper_define NAME VALUE — one C string #define. A quote, backslash or
# newline cannot be put in a C string literal safely: emit an #error instead
# so the build fails loudly.
helper_define() {
    case "$2" in
        *'"'*|*\\*|*$'\n'*) printf '#error "%s contains a quote, backslash or newline"\n' "$1" ;;
        *) printf '#define %s "%s"\n' "$1" "$2" ;;
    esac
}

# phys_path PATH — PATH with its deepest existing ancestor resolved to a
# physical path (/var -> /private/var), the missing tail appended unchanged.
phys_path() {
    local p="$1" tail="" base
    while [ -n "$p" ] && [ "$p" != "/" ] && [ ! -d "$p" ]; do
        base="${p##*/}"
        tail="/${base}${tail}"
        p="${p%/*}"
    done
    [ -n "$p" ] || p="/"
    p="$(cd "$p" 2>/dev/null && pwd -P)" || { printf '%s' "$1"; return 0; }
    [ "$p" = "/" ] && p=""
    printf '%s%s' "$p" "$tail"
}

# The HOME the startup script gets (never the caller's).
helper_home() { phys_path "${AITF_HOST_HELPER_HOME:-$HOME}"; }

# The PATH the startup script gets: the host-ready LaunchAgent's PATH.
helper_path() { printf '%s' "${AITF_HOST_HELPER_PATH:-/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin}"; }

# The only directory --result files may be written in. Same derivation as
# kb-host-ready.sh's _hr_run_via_helper (KB_HOST_READY_HELPER_DIR, else
# <dirname of KB_HOST_READY_STATE_FILE>/host-helper).
helper_result_dir() {
    local d="${AITF_HOST_HELPER_RESULT_DIR:-${KB_HOST_READY_HELPER_DIR:-}}"
    if [ -z "$d" ]; then
        d="${KB_HOST_READY_STATE_FILE:-$HOME/.aiteamforge/run/host-ready.state}"
        d="$(dirname "$d")/host-helper"
    fi
    phys_path "$d"
}

# The only tree --probe may look at: iCloud Drive (not resolved: walking into
# it from an ungranted shell is exactly the read we are diagnosing).
helper_probe_root() {
    if [ -n "${AITF_HOST_HELPER_PROBE_ROOT:-}" ]; then
        phys_path "$AITF_HOST_HELPER_PROBE_ROOT"
    else
        printf '%s/Library/Mobile Documents/com~apple~CloudDocs' "$(helper_home)"
    fi
}

# helper_allowed_dir — the directory baked into the helper (physical path).
# Same default as kb-host-ready.sh's KB_HOST_READY_WORKING_DIR so the restore's
# <team>-startup.sh scripts are inside it.
helper_allowed_dir() {
    local d="${AITF_HOST_HELPER_ALLOWED_DIR:-${KB_HOST_READY_WORKING_DIR:-${AITEAMFORGE_DIR:-$HOME/dev-team}}}"
    (cd "$d" 2>/dev/null && pwd -P) || printf '%s' "$d"
}
DEFAULT_PROBE_PATH="$HOME/Library/Mobile Documents/com~apple~CloudDocs"

log()  { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
err()  { printf 'ERROR: %s\n' "$*" >&2; }

# ─────────────────────────────────────────────────────────────────────────────
# The helper's C source. Changing ANY byte here changes the source hash, so the
# next `install` rebuilds and every machine must re-grant Full Disk Access.
# Keep it small and change it rarely.
# ─────────────────────────────────────────────────────────────────────────────
helper_c_source() {
    # The one build-time input: the only directory whose *-startup.sh files the
    # helper will run (XACA-2110-016). It is part of the hashed source, so a
    # different directory means a different bundle (and a new grant). A quote,
    # backslash or newline cannot be put in a C string literal safely: emit an
    # #error so the build fails loudly instead.
    # XACA-2110 review round 3: HOME, PATH, the result directory and the probe
    # root are baked in the same way, so nothing a caller passes to `open`
    # (--env, --result, --probe, --cwd) can steer what runs with the grant.
    helper_define AITF_ALLOWED_DIR "$(helper_allowed_dir)"
    helper_define AITF_HOME "$(helper_home)"
    helper_define AITF_PATH "$(helper_path)"
    helper_define AITF_RESULT_DIR "$(helper_result_dir)"
    helper_define AITF_PROBE_ROOT "$(helper_probe_root)"
    cat <<'CSRC'
/* aitf-host-helper (XACA-2110): becomes the TCC responsible process for a
 * team startup script and the tmux server it forks, and stays alive while
 * that server is alive. Built and signed by scripts/kb-host-helper.sh.
 *
 *   aitf-host-helper [--result F] [--cwd D] [--deadline EPOCH]
 *                    [--hold-socket S] -- PROGRAM [ARGS...]
 *     PROGRAM must resolve (realpath) to a <name>-startup.sh file directly
 *     inside AITF_ALLOWED_DIR, fixed at build time. Anything else is refused
 *     (result "refused", rc 126): once granted Full Disk Access this app must
 *     not be a general "run anything with FDA" launcher (XACA-2110-016).
 *     Nothing else the caller passes is trusted either: the program gets a
 *     fresh environment (HOME, PATH, AITEAMFORGE_DIR fixed at build time),
 *     runs in AITF_ALLOWED_DIR (--cwd is ignored), --result must be a
 *     <name>.result file in AITF_RESULT_DIR and --probe must lie under
 *     AITF_PROBE_ROOT. Bad --result: nothing is written or run (rc 2).
 *   aitf-host-helper --probe DIR [--result F]
 *   aitf-host-helper --responsible PID...
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern pid_t responsibility_get_pid_responsible_for_pid(pid_t);

#define HOLD_INTERVAL 30
#define STARTUP_SUFFIX "-startup.sh"

#if !defined(AITF_ALLOWED_DIR) || !defined(AITF_HOME) || !defined(AITF_PATH) \
    || !defined(AITF_RESULT_DIR) || !defined(AITF_PROBE_ROOT)
#error "the AITF_* build-time paths must all be defined"
#endif

/* 1 = path is root or beneath it. */
static int under(const char *path, const char *root) {
    size_t n = strlen(root);
    return n > 0 && strncmp(path, root, n) == 0 && (path[n] == '\0' || path[n] == '/');
}

/* 1 = some component of p is "." or "..". */
static int has_dot_component(const char *p) {
    const char *c = p;
    while ((c = strchr(c, '/')) != NULL) {
        c++;
        if (c[0] == '.' && (c[1] == '/' || c[1] == '\0')) return 1;
        if (c[0] == '.' && c[1] == '.' && (c[2] == '/' || c[2] == '\0')) return 1;
    }
    return 0;
}

/* 1 = path is AITF_RESULT_DIR/<name>.result (parent resolved with realpath). */
static int result_allowed(const char *path) {
    char parent[PATH_MAX], real[PATH_MAX];
    const char *slash = strrchr(path, '/'), *base;
    size_t bl, pl;
    if (!slash) return 0;
    base = slash + 1;
    bl = strlen(base);
    if (base[0] == '.' || bl <= 7 || strcmp(base + bl - 7, ".result") != 0) return 0;
    pl = (size_t)(slash - path);
    if (pl == 0 || pl >= sizeof parent) return 0;
    memcpy(parent, path, pl);
    parent[pl] = '\0';
    if (!realpath(parent, real)) return 0;
    return strcmp(real, AITF_RESULT_DIR) == 0;
}

/* 1 = dir lies under AITF_PROBE_ROOT. Resolved with realpath when possible;
 * a denied or missing leaf is judged by its resolved parent. */
static int probe_allowed(const char *dir) {
    char real[PATH_MAX], parent[PATH_MAX], joined[PATH_MAX];
    const char *slash;
    size_t pl;
    if (dir[0] != '/' || has_dot_component(dir)) return 0;
    if (realpath(dir, real)) return under(real, AITF_PROBE_ROOT);
    slash = strrchr(dir, '/');
    pl = (size_t)(slash - dir);
    if (pl > 0 && pl < sizeof parent) {
        memcpy(parent, dir, pl);
        parent[pl] = '\0';
        if (realpath(parent, real)
            && snprintf(joined, sizeof joined, "%s%s", real, slash) < (int)sizeof joined)
            return under(joined, AITF_PROBE_ROOT);
    }
    return under(dir, AITF_PROBE_ROOT);
}

/* The startup program's whole environment: fixed values plus a few inert
 * pass-throughs. BASH_ENV, ENV, SHELLOPTS, PS4, IFS, DYLD_*, BASH_FUNC_*,
 * a caller's HOME/PATH/AITEAMFORGE_DIR ... are all dropped. */
static char *child_env[16];
static int child_envn = 0;
static void env_add(const char *k, const char *v) {
    size_t n;
    char *e;
    if (!v || strchr(v, '\n') || child_envn >= 15) return;
    n = strlen(k) + strlen(v) + 2;
    if ((e = malloc(n)) == NULL) return;
    snprintf(e, n, "%s=%s", k, v);
    child_env[child_envn++] = e;
    child_env[child_envn] = NULL;
}
/* TMPDIR/TMUX_TMPDIR pass only as an absolute, dot-free directory owned by
 * this user and writable by no one else; anything else is dropped. */
static void env_add_own_dir(const char *k) {
    const char *v = getenv(k);
    struct stat st;
    if (!v || v[0] != '/' || has_dot_component(v)) return;
    if (stat(v, &st) != 0 || !S_ISDIR(st.st_mode)) return;
    if (st.st_uid != getuid() || (st.st_mode & (S_IWGRP | S_IWOTH))) return;
    env_add(k, v);
}
static void build_child_env(void) {
    static const char *keep[] = { "LANG", "LC_ALL", "LC_CTYPE", NULL };
    struct passwd *pw = getpwuid(getuid());
    int k;
    env_add("HOME", AITF_HOME);
    env_add("PATH", AITF_PATH);
    env_add("AITEAMFORGE_DIR", AITF_ALLOWED_DIR);
    env_add("AITF_NO_ITERM_GUI", "1");
    if (pw && pw->pw_name) { env_add("USER", pw->pw_name); env_add("LOGNAME", pw->pw_name); }
    if (pw && pw->pw_shell) env_add("SHELL", pw->pw_shell);
    for (k = 0; keep[k]; k++) env_add(keep[k], getenv(keep[k]));
    env_add_own_dir("TMPDIR");
    env_add_own_dir("TMUX_TMPDIR");
}

static void say(const char *fmt, const char *a, long n) {
    char ts[32];
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", &tmv);
    printf("[%s] aitf-host-helper[%ld]: ", ts, (long)getpid());
    printf(fmt, a ? a : "", n);
    printf("\n");
    fflush(stdout);
}

/* Write <base of path> in AITF_RESULT_DIR via a temp name, never through a link:
 * the dir is pinned by an O_NOFOLLOW fd, the temp file is created O_EXCL|O_NOFOLLOW
 * (a planted symlink or hard link at the temp name is unlinked, never written
 * through; a second plant fails the write), then renameat over the final name. */
static int write_result(const char *path, const char *text) {
    char tmp[NAME_MAX + 1];
    const char *base;
    int dfd, fd = -1, tries, rc;
    if (!path) return 0;
    base = strrchr(path, '/');
    base = base ? base + 1 : path;
    if (!*base) return -1;
    if (snprintf(tmp, sizeof tmp, "%s.tmp.%ld", base, (long)getpid()) >= (int)sizeof tmp) return -1;
    dfd = open(AITF_RESULT_DIR, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dfd < 0) return -1;
    for (tries = 0; tries < 2; tries++) {
        fd = openat(dfd, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        if (fd >= 0 || errno != EEXIST || tries > 0) break;
        unlinkat(dfd, tmp, 0);   /* removes the planted name, not its target */
    }
    if (fd < 0) { close(dfd); return -1; }
    size_t len = strlen(text);
    ssize_t w = write(fd, text, len);
    close(fd);
    if (w != (ssize_t)len) { unlinkat(dfd, tmp, 0); close(dfd); return -1; }
    rc = renameat(dfd, tmp, dfd, base);
    close(dfd);
    return rc;
}

/* 1 = a server accepts connections on the socket, 0 = gone. */
static int socket_alive(const char *path) {
    struct sockaddr_un sa;
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    if (strlen(path) >= sizeof sa.sun_path) return 0;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    strncpy(sa.sun_path, path, sizeof sa.sun_path - 1);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return 1; /* cannot tell: assume alive, re-check later */
    int rc = connect(fd, (struct sockaddr *)&sa, sizeof sa);
    close(fd);
    return rc == 0;
}

/* 1 = PROGRAM resolves to <name>-startup.sh directly in AITF_ALLOWED_DIR
 * (resolved path in real), 0 = refused, -1 = does not exist. */
static int program_allowed(const char *prog, char *real) {
    const char *dir = AITF_ALLOWED_DIR, *base;
    size_t dl = strlen(dir), bl, sl = strlen(STARTUP_SUFFIX);
    if (!realpath(prog, real)) return errno == ENOENT ? -1 : 0;
    if (dl == 0 || strncmp(real, dir, dl) != 0 || real[dl] != '/') return 0;
    base = real + dl + 1;
    bl = strlen(base);
    if (strchr(base, '/') || bl <= sl || strcmp(base + bl - sl, STARTUP_SUFFIX) != 0) return 0;
    return 1;
}

static int do_probe(const char *dir, const char *result) {
    char buf[512];
    DIR *d = opendir(dir);
    if (!d) {
        int e = errno;
        snprintf(buf, sizeof buf, "denied %d %s\n", e, strerror(e));
        write_result(result, buf);
        printf("%s", buf);
        return 1;
    }
    long n = 0;
    errno = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") && strcmp(de->d_name, "..")) n++;
    }
    int e = errno;
    closedir(d);
    if (e != 0) {
        snprintf(buf, sizeof buf, "denied %d %s\n", e, strerror(e));
        write_result(result, buf);
        printf("%s", buf);
        return 1;
    }
    snprintf(buf, sizeof buf, "ok %ld\n", n);
    write_result(result, buf);
    printf("%s", buf);
    return 0;
}

int main(int argc, char **argv) {
    const char *result = NULL, *cwd = NULL, *hold = NULL, *probe = NULL;
    long deadline = 0;
    int i = 1;

    if (argc >= 2 && strcmp(argv[1], "--responsible") == 0) {
        for (i = 2; i < argc; i++) {
            pid_t p = (pid_t)atol(argv[i]);
            printf("%ld %ld\n", (long)p, (long)responsibility_get_pid_responsible_for_pid(p));
        }
        return 0;
    }
    for (; i < argc; i++) {
        if (strcmp(argv[i], "--") == 0) { i++; break; }
        if (i + 1 >= argc) { fprintf(stderr, "aitf-host-helper: %s needs a value\n", argv[i]); return 2; }
        if (strcmp(argv[i], "--result") == 0) result = argv[++i];
        else if (strcmp(argv[i], "--cwd") == 0) cwd = argv[++i];
        else if (strcmp(argv[i], "--hold-socket") == 0) hold = argv[++i];
        else if (strcmp(argv[i], "--deadline") == 0) deadline = atol(argv[++i]);
        else if (strcmp(argv[i], "--probe") == 0) probe = argv[++i];
        else { fprintf(stderr, "aitf-host-helper: unknown option %s\n", argv[i]); return 2; }
    }
    if (result && !result_allowed(result)) {
        say("refusing --result %s: only <name>.result in " AITF_RESULT_DIR, result, 0);
        return 2;
    }
    if (probe) {
        if (!probe_allowed(probe)) {
            say("refusing --probe %s: only paths under " AITF_PROBE_ROOT, probe, 0);
            write_result(result, "refused\n");
            return 2;
        }
        return do_probe(probe, result);
    }
    if (i >= argc) { fprintf(stderr, "aitf-host-helper: no program given\n"); return 2; }

    char real[PATH_MAX];
    int allowed = program_allowed(argv[i], real);
    if (allowed < 0) {
        say("program %s does not exist", argv[i], 0);
        write_result(result, "rc 127\n");
        return 127;
    }
    if (allowed == 0) {
        say("refusing %s: only <team>-startup.sh directly in " AITF_ALLOWED_DIR " may run", argv[i], 0);
        write_result(result, "refused\n");
        return 126;
    }

    signal(SIGHUP, SIG_IGN);
    signal(SIGPIPE, SIG_IGN);
    (void)cwd;   /* accepted for compatibility, never trusted */
    if (chdir(AITF_ALLOWED_DIR) != 0) say("cannot chdir to %s (continuing)", AITF_ALLOWED_DIR, 0);
    build_child_env();

    say("starting %s", argv[i], 0);
    pid_t child = fork();
    if (child < 0) { write_result(result, "rc 126\n"); return 126; }
    if (child == 0) {
        signal(SIGHUP, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);
        execve(real, &argv[i], child_env);   /* the checked path; only the built env */
        fprintf(stderr, "aitf-host-helper: exec %s: %s\n", argv[i], strerror(errno));
        _exit(127);
    }

    int status = 0, rc = 0;
    for (;;) {
        pid_t w = waitpid(child, &status, WNOHANG);
        if (w == child) {
            rc = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
            break;
        }
        if (w < 0 && errno != EINTR) { rc = 125; break; }
        if (deadline > 0 && time(NULL) >= deadline) {
            say("deadline reached; killing %s", argv[i], 0);
            kill(child, SIGKILL);
            waitpid(child, &status, 0);
            rc = 124;
            break;
        }
        usleep(200000);
    }
    char buf[32];
    snprintf(buf, sizeof buf, "rc %d\n", rc);
    if (write_result(result, buf) != 0) say("could not write result file %s", result, 0);
    say("startup exited rc=%s%ld", "", rc);

    if (hold) {
        /* Stay the responsible process while the tmux server lives. */
        say("holding while %s is alive", hold, 0);
        while (socket_alive(hold)) sleep(HOLD_INTERVAL);
        say("server on %s gone; exiting", hold, 0);
    }
    return rc;
}
CSRC
}

helper_info_plist() {
    # $1 = source hash
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>${HELPER_BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>${HELPER_EXE}</string>
    <key>CFBundleName</key><string>AITeamForge Host Helper</string>
    <key>CFBundleDisplayName</key><string>AITeamForge Host Helper</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>LSBackgroundOnly</key><true/>
    <key>AITFSourceHash</key><string>$1</string>
</dict>
</plist>
PLIST
}

source_hash() {
    # The plist template is hashed too (with a fixed placeholder) because it is
    # part of the signed bundle.
    { helper_c_source; helper_info_plist "-"; } | shasum -a 256 | awk '{print $1}'
}

installed_hash() {
    local plist="$AITF_HOST_HELPER_APP/Contents/Info.plist"
    [ -f "$plist" ] || return 1
    /usr/bin/plutil -extract AITFSourceHash raw -o - "$plist" 2>/dev/null
}

resolve_cc() {
    if [ -n "${AITF_HOST_HELPER_CC:-}" ]; then
        printf '%s' "$AITF_HOST_HELPER_CC"; return 0
    fi
    local c
    for c in clang cc; do
        if command -v "$c" >/dev/null 2>&1 && "$c" --version >/dev/null 2>&1; then
            printf '%s' "$c"; return 0
        fi
    done
    return 1
}

# build_bundle <dest.app> — compile, assemble and ad-hoc sign.
build_bundle() {
    local app="$1" cc hash work
    cc="$(resolve_cc)" || {
        err "no working C compiler (clang). Install the Xcode Command Line Tools: xcode-select --install"
        return 1
    }
    hash="$(source_hash)"
    work="$(mktemp -d "${TMPDIR:-/tmp}/aitf-host-helper.XXXXXX")" || { err "mktemp failed"; return 1; }
    helper_c_source > "$work/helper.c"
    mkdir -p "$app/Contents/MacOS" || { err "cannot create $app"; return 1; }
    if ! "$cc" -O2 -Wall -o "$app/Contents/MacOS/$HELPER_EXE" "$work/helper.c" 2>"$work/cc.log"; then
        err "compile failed:"; cat "$work/cc.log" >&2
        rm -f "$work/helper.c" "$work/cc.log"; rmdir "$work" 2>/dev/null
        return 1
    fi
    rm -f "$work/helper.c" "$work/cc.log"; rmdir "$work" 2>/dev/null
    helper_info_plist "$hash" > "$app/Contents/Info.plist"
    if ! codesign --force --sign - --identifier "$HELPER_BUNDLE_ID" "$app" >/dev/null 2>&1; then
        err "ad-hoc codesign failed for $app"
        return 1
    fi
    return 0
}

# A path is only ever replaced if it is unmistakably OUR bundle.
is_our_bundle() {
    local app="$1" id
    case "$app" in *.app) ;; *) return 1 ;; esac
    [ -f "$app/Contents/Info.plist" ] || return 1
    id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null)"
    [ "$id" = "$HELPER_BUNDLE_ID" ]
}

cmd_build() {
    local out=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --out) [ $# -ge 2 ] || { err "build: --out needs a value"; return 2; }; out="$2"; shift 2 ;;
            *) err "build: unknown argument '$1'"; return 2 ;;
        esac
    done
    [ -n "$out" ] || out="$(mktemp -d "${TMPDIR:-/tmp}/aitf-host-helper-build.XXXXXX")" || return 1
    local app="$out/AITeamForgeHostHelper.app"
    build_bundle "$app" || return 1
    log "built: $app (source hash $(source_hash))"
}

cmd_install() {
    local force=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) force=1; shift ;;
            *) err "install: unknown argument '$1'"; return 2 ;;
        esac
    done
    local want have
    mkdir -p "$(helper_result_dir)" 2>/dev/null || true   # the helper's only --result dir
    want="$(source_hash)"
    have="$(installed_hash 2>/dev/null || true)"
    if [ "$force" -eq 0 ] && [ "$have" = "$want" ] && codesign --verify "$AITF_HOST_HELPER_APP" >/dev/null 2>&1; then
        log "up to date: $AITF_HOST_HELPER_APP (source hash $want) — not rebuilt, so an existing Full Disk Access grant stays valid"
        return 0
    fi
    if [ -e "$AITF_HOST_HELPER_APP" ] && ! is_our_bundle "$AITF_HOST_HELPER_APP"; then
        err "install: $AITF_HOST_HELPER_APP exists and is not the AITeamForge Host Helper — refusing to replace it"
        return 1
    fi
    local parent staging
    parent="$(dirname "$AITF_HOST_HELPER_APP")"
    mkdir -p "$parent" || { err "cannot create $parent"; return 1; }
    staging="$parent/.AITeamForgeHostHelper.$$.app"
    if ! build_bundle "$staging"; then
        is_our_bundle "$staging" && rm -rf -- "$staging"
        [ -d "$staging" ] && warn "left a partial build at $staging"
        return 1
    fi
    if [ -e "$AITF_HOST_HELPER_APP" ]; then
        rm -rf -- "$AITF_HOST_HELPER_APP" || { err "cannot remove the old $AITF_HOST_HELPER_APP"; return 1; }
    fi
    mv "$staging" "$AITF_HOST_HELPER_APP" || { err "cannot move the new bundle into place"; return 1; }
    log "installed: $AITF_HOST_HELPER_APP (source hash $want)"
    if [ -n "$have" ]; then
        log "NOTE: the helper was REBUILT, so its Full Disk Access grant no longer applies."
    fi
    log "NEXT (one time, by hand): System Settings > Privacy & Security > Full Disk Access >"
    log "  remove any old 'AITeamForge Host Helper' row, then '+' and add $AITF_HOST_HELPER_APP"
    log "  Then verify with: $SELF_CMD probe"
    return 0
}

cmd_status() {
    local quiet=0
    [ "${1:-}" = "--quiet" ] && quiet=1
    local want have rc=0
    want="$(source_hash)"
    if [ ! -d "$AITF_HOST_HELPER_APP" ]; then
        [ "$quiet" -eq 1 ] || log "helper: MISSING at $AITF_HOST_HELPER_APP (run: $SELF_CMD install)"
        return 1
    fi
    have="$(installed_hash 2>/dev/null || true)"
    if ! codesign --verify "$AITF_HOST_HELPER_APP" >/dev/null 2>&1; then
        [ "$quiet" -eq 1 ] || log "helper: INVALID signature at $AITF_HOST_HELPER_APP (run: $SELF_CMD install --force, then re-grant Full Disk Access)"
        return 1
    fi
    if [ "$have" != "$want" ]; then
        [ "$quiet" -eq 1 ] || log "helper: STALE at $AITF_HOST_HELPER_APP (installed $have, source $want; run: $SELF_CMD install, then re-grant Full Disk Access)"
        rc=1
    else
        [ "$quiet" -eq 1 ] || log "helper: installed and current at $AITF_HOST_HELPER_APP (source hash $want)"
    fi
    if [ "$quiet" -eq 0 ] && ! resolve_cc >/dev/null 2>&1; then
        log "note: no C compiler on this host; install/rebuild needs: xcode-select --install"
    fi
    return $rc
}

cmd_probe() {
    local path="${1:-$DEFAULT_PROBE_PATH}"
    if [ ! -x "$AITF_HOST_HELPER_APP/Contents/MacOS/$HELPER_EXE" ]; then
        log "probe: UNAVAILABLE — helper not installed at $AITF_HOST_HELPER_APP (run: $SELF_CMD install)"
        return 3
    fi
    local dir res line deadline detail
    # The helper writes --result only inside its build-time result directory.
    dir="$(helper_result_dir)"
    mkdir -p "$dir" 2>/dev/null || { log "probe: UNAVAILABLE — cannot create $dir"; return 3; }
    res="$dir/probe-$$.result"
    rm -f -- "$res"
    if ! "$AITF_HOST_HELPER_OPEN" -g -n -a "$AITF_HOST_HELPER_APP" --args --probe "$path" --result "$res" >/dev/null 2>&1; then
        rm -f -- "$res"
        log "probe: UNAVAILABLE — could not launch the helper with open (no GUI login session, e.g. SSH only?)"
        return 3
    fi
    deadline=$(( $(date +%s) + AITF_HOST_HELPER_PROBE_TIMEOUT ))
    while [ ! -f "$res" ]; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            # A read that macOS is holding for a consent prompt blocks inside
            # opendir() (measured on ai-sol: the first iCloud Drive read by a
            # never-granted helper). Do not leave that helper behind.
            pkill -f -- "--result $res" >/dev/null 2>&1
            rm -f -- "$res"
            log "probe: UNAVAILABLE — the helper did not report within ${AITF_HOST_HELPER_PROBE_TIMEOUT}s. macOS may be showing a privacy prompt for 'AITeamForge Host Helper': click Allow, or grant it Full Disk Access (docs/host-ready-runbook.md), then probe again."
            return 3
        fi
        sleep 0.2
    done
    line="$(head -n 1 "$res")"
    rm -f -- "$res"
    case "$line" in
        "ok "*)
            log "probe: OK — the helper can read $path (${line#ok } entries)"
            return 0
            ;;
        "denied "[0-9]*)
            # The helper says "denied <errno> <strerror>" for EVERY failed read.
            # Only EPERM/EACCES are denials a grant can fix. (Sorted out here, not
            # in the C source: changing that voids every existing grant.)
            detail="${line#denied }"
            case "${detail%% *}" in
                1|13)   # EPERM, EACCES
                    log "probe: DENIED — the helper cannot read $path (errno $detail). Grant Full Disk Access to $AITF_HOST_HELPER_APP (docs/host-ready-runbook.md). Restored teams will get EPERM on iCloud Drive until then."
                    return 1
                    ;;
                2|20)   # ENOENT, ENOTDIR
                    log "probe: UNAVAILABLE — folder does not exist: $path (errno $detail). Is iCloud Drive signed in on this Mac?"
                    return 3
                    ;;
                *)
                    log "probe: UNAVAILABLE — the helper could not read $path (errno $detail). That is not a privacy denial, so this probe says nothing about the Full Disk Access grant."
                    return 3
                    ;;
            esac
            ;;
        refused)
            log "probe: UNAVAILABLE — the helper only probes paths under $(helper_probe_root); it refused $path"
            return 3
            ;;
        *)
            log "probe: UNAVAILABLE — unrecognised helper result: $line"
            return 3
            ;;
    esac
}

cmd_responsible() {
    local bin="$AITF_HOST_HELPER_APP/Contents/MacOS/$HELPER_EXE"
    [ -x "$bin" ] || { err "responsible: helper not installed at $AITF_HOST_HELPER_APP"; return 1; }
    [ $# -gt 0 ] || { err "responsible: give one or more pids"; return 2; }
    local line pid rpid comm
    while IFS= read -r line; do
        pid="${line%% *}"; rpid="${line##* }"
        comm="$(ps -o comm= -p "$rpid" 2>/dev/null)"; comm="${comm%%$'\n'*}"
        printf '%s %s %s\n' "$pid" "$rpid" "${comm:-?}"
    done <<< "$("$bin" --responsible "$@")"
}

usage() {
    sed -n '2,/^# XACA-2110$/p' "$0" | sed 's/^# \{0,1\}//'
    printf '\nRun this copy as: %s <command>\n' "$SELF_CMD"
}

main() {
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    case "$sub" in
        install)      cmd_install "$@" ;;
        build)        cmd_build "$@" ;;
        status)       cmd_status "$@" ;;
        probe)        cmd_probe "$@" ;;
        responsible)  cmd_responsible "$@" ;;
        path)         printf '%s\n' "$AITF_HOST_HELPER_APP" ;;
        source-hash)  source_hash ;;
        -h|--help|help) usage ;;
        *) usage >&2; return 2 ;;
    esac
}

main "$@"
