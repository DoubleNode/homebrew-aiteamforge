#!/bin/bash
# retired-persona-files.sh -- XACA-1918: the retired-persona manifest reader, the
# upgrade-time prune and the doctor report, in ONE place so upgrade and both doctors
# (libexec/commands/aiteamforge-doctor.sh, bin/aiteamforge-doctor.sh) agree.
#
# WHY: a persona recast (XACA-1885 Keeley -> Rebecca) or rename (XACA-1723) retires
# files from the tap, but a consumer's working dir (~/aiteamforge) keeps its copies.
# The persona refresh correctly never deletes unknown files (they may be the user's),
# so the retired ones stayed forever (M1Mini, 2026-11-19). The fix is a REVIEWED list:
# share/config/retired-persona-files.tsv names exactly the files a recast retired.
# Upgrade prunes ONLY those; everything else is reported, never touched.
#
# Canonical: dev-team tap-src/libexec/lib/retired-persona-files.sh, mirrored by
# sync-tap.sh to the tap's libexec/lib/. Edit the dev-team copy.
#
# Safety rules (each is tested in dev-team tests/test-xaca-1918-retired-persona-prune.sh):
#   - Path allow-list (rpf_valid_entry_path). One bad line = the WHOLE manifest is
#     refused and nothing is pruned (fail closed).
#   - Shipped-name guard: a file whose basename the Cellar still ships under
#     share/personas, share/terminals or share/themes is kept. An unreadable share/
#     refuses the whole prune.
#   - A symlink, a non-regular file, or a path whose parent resolves outside the
#     working dir is refused, never followed.
#   - Backup first. Every planned file is copied under the backup root; if any copy
#     fails, nothing is deleted.
#   - --dry-run only reports.
#
# Bash 3.2 compatible (/bin/bash on macOS): no associative arrays, no mapfile. Safe
# under the callers' `set -eo pipefail`: every helper that can "fail" as a value
# returns through `if`/`||`, never as a bare statement.
# shellcheck disable=SC2034  # RPF_* counters are read by the sourcing script

# Log through the caller's print_* helpers when it has them (upgrade), else plain echo.
_rpf_log() {
  local level="$1" msg="$2"
  case "$level" in
    ok)   if declare -F print_success >/dev/null 2>&1; then print_success "$msg"; else echo "OK: $msg"; fi ;;
    warn) if declare -F print_warning >/dev/null 2>&1; then print_warning "$msg"; else echo "WARN: $msg"; fi ;;
    *)    if declare -F print_info >/dev/null 2>&1; then print_info "$msg"; else echo "INFO: $msg"; fi ;;
  esac
}

# rpf_valid_segment <segment> <allow-dot:0|1>: one path segment, no glob, no space.
_rpf_valid_segment() {
  local s="$1" allow_dot="$2"
  [ -n "$s" ] || return 1
  case "$s" in
    .*) return 1 ;;
  esac
  if [ "$allow_dot" = 1 ]; then
    case "$s" in *[!A-Za-z0-9._-]*) return 1 ;; esac
  else
    case "$s" in *[!A-Za-z0-9_-]*) return 1 ;; esac
  fi
  case "$s" in *..*) return 1 ;; esac
  return 0
}

# rpf_valid_entry_path <path>: 0 when <path> is one of the allowed shapes.
rpf_valid_entry_path() {
  local p="$1" team sub name rest
  case "$p" in
    /*|*//*|*/) return 1 ;;
  esac
  case "$p" in
    avatars/*)
      name="${p#avatars/}"
      case "$name" in */*) return 1 ;; esac
      _rpf_valid_segment "$name" 1 || return 1
      case "$name" in *.png) return 0 ;; esac
      return 1
      ;;
  esac
  team="${p%%/*}"
  rest="${p#*/}"
  [ "$rest" != "$p" ] || return 1
  _rpf_valid_segment "$team" 0 || return 1
  case "$rest" in
    personas/agents/*)  sub=agents;  name="${rest#personas/agents/}" ;;
    personas/avatars/*) sub=avatars; name="${rest#personas/avatars/}" ;;
    *) return 1 ;;
  esac
  case "$name" in */*) return 1 ;; esac
  _rpf_valid_segment "$name" 1 || return 1
  case "$sub:$name" in
    agents:*.md|avatars:*.png) return 0 ;;
  esac
  return 1
}

# rpf_read_manifest <manifest>
# Prints one "<ticket>\t<path>" line per entry on stdout. Returns 0 when every line is
# valid; 3 when the manifest file is absent (an older release that ships none); 2 when
# it is unreadable or ANY line is invalid or duplicated (diagnostics on stderr, nothing
# on stdout, so a caller cannot act on half a manifest).
rpf_read_manifest() {
  local manifest="$1" line ticket path extra n=0 bad=0 out="" seen=$'\n'
  if [ ! -e "$manifest" ]; then
    return 3
  fi
  if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
    echo "retired-persona manifest ${manifest} is not a readable file" >&2
    return 2
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    case "$line" in
      ''|'#'*) continue ;;
    esac
    ticket="${line%%$'\t'*}"
    if [ "$ticket" = "$line" ]; then
      echo "retired-persona manifest line ${n}: no TAB between ticket and path" >&2
      bad=$((bad + 1)); continue
    fi
    path="${line#*$'\t'}"
    extra="${path#*$'\t'}"
    if [ "$extra" != "$path" ]; then
      echo "retired-persona manifest line ${n}: more than two fields" >&2
      bad=$((bad + 1)); continue
    fi
    case "$ticket" in
      *[!A-Z0-9-]*|'') echo "retired-persona manifest line ${n}: bad ticket id '${ticket}'" >&2
                       bad=$((bad + 1)); continue ;;
    esac
    if ! rpf_valid_entry_path "$path"; then
      echo "retired-persona manifest line ${n}: path '${path}' is outside the allow-list" >&2
      bad=$((bad + 1)); continue
    fi
    case "$seen" in
      *$'\n'"$path"$'\n'*)
        echo "retired-persona manifest line ${n}: '${path}' is listed twice" >&2
        bad=$((bad + 1)); continue ;;
    esac
    seen="${seen}${path}"$'\n'
    out="${out}${ticket}"$'\t'"${path}"$'\n'
  done < "$manifest"
  if [ "$bad" -gt 0 ]; then
    echo "retired-persona manifest ${manifest}: ${bad} invalid line(s) — refusing the whole manifest" >&2
    return 2
  fi
  printf '%s' "$out"
  return 0
}

# rpf_share_readable <share>: the guard needs to see what the Cellar ships.
rpf_share_readable() {
  local share="$1"
  [ -d "$share/personas" ] && [ -r "$share/personas" ] && [ -x "$share/personas" ]
}

# rpf_cellar_ships <share> <path>: 0 when the Cellar still ships a file with this
# path's basename anywhere under share/personas, share/terminals or share/themes.
# Matching by NAME, not location, is deliberate: it can only keep more files.
rpf_cellar_ships() {
  local share="$1" base hit d
  base="${2##*/}"
  for d in "$share/personas" "$share/terminals" "$share/themes"; do
    [ -d "$d" ] || continue
    hit="$(find "$d" -name "$base" -type f -print -quit 2>/dev/null || true)"
    [ -n "$hit" ] && return 0
  done
  return 1
}

# rpf_inside_working_dir <wd> <target>: the target's parent dir resolves (physically)
# inside the working dir, so a symlinked team or personas dir cannot redirect a delete.
rpf_inside_working_dir() {
  local wd="$1" target="$2" real_wd real_parent
  real_wd="$(cd -P "$wd" 2>/dev/null && pwd)" || return 1
  real_parent="$(cd -P "$(dirname "$target")" 2>/dev/null && pwd)" || return 1
  case "$real_parent/" in
    "$real_wd"/*) return 0 ;;
  esac
  return 1
}

# _rpf_trim_backups <backup_root>: keep the newest RPF_BACKUP_KEEP (default 10) run dirs,
# the same retention idea as the persona refresh's _xaca0925_prune_persona_backups.
# Only <YYYYMMDD-HHMMSS> dirs are ever considered; anything else in the root is left.
_rpf_trim_backups() {
  local root="$1" keep="${RPF_BACKUP_KEEP:-10}" d n=0 runs="" p
  case "$keep" in ''|*[!0-9]*) keep=10 ;; esac
  [ -d "$root" ] || return 0
  for p in "$root"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]; do
    [ -d "$p" ] || continue
    runs="${runs}${p##*/}"$'\n'
  done
  # Newest first: the names sort chronologically.
  for d in $(printf '%s' "$runs" | sort -r); do
    n=$((n + 1))
    [ "$n" -le "$keep" ] && continue
    [ -d "${root}/${d}" ] && [ ! -L "${root}/${d}" ] || continue
    rm -rf "${root:?}/${d:?}" 2>/dev/null || _rpf_log warn "Could not remove old retired-persona backup ${root}/${d}"
  done
  return 0
}

# rpf_prune <manifest> <working_dir> <share> <backup_root> <dry_run:true|false>
# Counters (globals): RPF_PRUNED RPF_PLANNED RPF_KEPT_SHIPPED RPF_ABSENT RPF_REFUSED
# RPF_FAILED. Returns 0 on success (including nothing to do and an absent manifest); 1
# when the backup failed (nothing deleted) or a delete failed; 2 when the manifest or
# share/ was refused (nothing deleted).
rpf_prune() {
  local manifest="$1" wd="$2" share="$3" backup_root="$4" dry_run="$5"
  local entries rc=0 ticket path target ts backup_dir planned="" failed=0
  RPF_PRUNED=0 RPF_PLANNED=0 RPF_KEPT_SHIPPED=0 RPF_ABSENT=0 RPF_REFUSED=0 RPF_FAILED=0

  entries="$(rpf_read_manifest "$manifest")" || rc=$?
  if [ "$rc" -eq 3 ]; then
    _rpf_log info "Retired-persona manifest not shipped in this release (${manifest}) — nothing to prune"
    return 0
  elif [ "$rc" -ne 0 ]; then
    _rpf_log warn "Retired-persona manifest refused (see the diagnostic above) — pruning nothing"
    return 2
  fi
  if ! rpf_share_readable "$share"; then
    _rpf_log warn "Cannot read the Cellar's ${share}/personas — cannot tell which files are still shipped, pruning nothing"
    return 2
  fi

  while IFS=$'\t' read -r ticket path; do
    [ -n "$path" ] || continue
    target="${wd}/${path}"
    if [ -L "$target" ]; then
      RPF_REFUSED=$((RPF_REFUSED + 1))
      _rpf_log warn "Retired persona file ${path} is a symlink — left in place (not followed)"
      continue
    fi
    if [ ! -e "$target" ]; then
      RPF_ABSENT=$((RPF_ABSENT + 1))
      continue
    fi
    if [ ! -f "$target" ]; then
      RPF_REFUSED=$((RPF_REFUSED + 1))
      _rpf_log warn "Retired persona path ${path} is not a regular file — left in place"
      continue
    fi
    if ! rpf_inside_working_dir "$wd" "$target"; then
      RPF_REFUSED=$((RPF_REFUSED + 1))
      _rpf_log warn "Retired persona file ${path} resolves outside ${wd} — left in place"
      continue
    fi
    if rpf_cellar_ships "$share" "$path"; then
      RPF_KEPT_SHIPPED=$((RPF_KEPT_SHIPPED + 1))
      _rpf_log info "Retired persona file ${path} (${ticket}) kept: this release still ships that name"
      continue
    fi
    RPF_PLANNED=$((RPF_PLANNED + 1))
    planned="${planned}${ticket}"$'\t'"${path}"$'\n'
  done <<EOF
$entries
EOF

  if [ "$RPF_PLANNED" -eq 0 ]; then
    return 0
  fi

  if [ "$dry_run" = true ]; then
    while IFS=$'\t' read -r ticket path; do
      [ -n "$path" ] || continue
      _rpf_log info "Would prune retired persona file ${path} (retired by ${ticket})"
    done <<EOF
$planned
EOF
    return 0
  fi

  ts="$(date +%Y%m%d-%H%M%S)"
  backup_dir="${backup_root}/${ts}"
  # Backup EVERY planned file before deleting ANY (fail closed).
  while IFS=$'\t' read -r ticket path; do
    [ -n "$path" ] || continue
    if ! mkdir -p "${backup_dir}/$(dirname "$path")" || ! cp -p "${wd}/${path}" "${backup_dir}/${path}"; then
      _rpf_log warn "Backup of ${path} to ${backup_dir} failed — pruning nothing (no retired persona file was deleted)"
      RPF_FAILED=$RPF_PLANNED
      return 1
    fi
  done <<EOF
$planned
EOF

  while IFS=$'\t' read -r ticket path; do
    [ -n "$path" ] || continue
    if rm -f "${wd}/${path}" && [ ! -e "${wd}/${path}" ]; then
      RPF_PRUNED=$((RPF_PRUNED + 1))
      _rpf_log info "Pruned retired persona file ${path} (retired by ${ticket}; backup: ${backup_dir}/${path})"
    else
      failed=$((failed + 1))
      _rpf_log warn "Could not delete retired persona file ${path} (its backup is at ${backup_dir}/${path})"
    fi
  done <<EOF
$planned
EOF
  RPF_FAILED=$failed
  _rpf_trim_backups "$backup_root"
  [ "$failed" -eq 0 ] || return 1
  return 0
}

# rpf_doctor_rows <manifest> <working_dir> <share>
# Report-only: prints "<sev>\t<message>\t<detail>" rows (sev = pass|warn|info) for the
# doctors to render through their own check_result. Never writes anything.
#   warn  a listed retired file is still present and no longer shipped (upgrade prunes it)
#   info  a listed file is present but still shipped (kept by the shipped-name guard)
#   warn  unlisted orphan persona .md files: in a shipped team's working dir, not shipped by
#         the Cellar, not in the manifest (never pruned; inspect, then list or delete by hand)
#   info  unlisted orphan avatar .png files (same rule; cosmetic, so info only)
#   info  unlisted persona .md files the user listed in <working_dir>/.persona-orphans-ignore
#         (one exact relative path per line, '#' comments). It silences only this WARN;
#         prune reads the manifest alone, so the ignore file can never cause a delete.
#   pass  nothing to report
#   warn  manifest absent / refused, or share/ unreadable (cannot check)
rpf_doctor_rows() {
  local manifest="$1" wd="$2" share="$3" entries rc=0 ticket path
  local leftovers="" n_left=0 kept="" n_kept=0 orphans="" n_orph=0 porph="" n_porph=0 tdir t sub f rel
  local ign="" n_ign=0 ignored="" line
  local tab=$'\t' nl=$'\n'

  # User ignore list for the unlisted-orphan WARN (review finding on PR #1547).
  if [ -f "${wd}/.persona-orphans-ignore" ] && [ -r "${wd}/.persona-orphans-ignore" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      case "$line" in ''|'#'*) continue ;; esac
      ign="${ign}${line}${nl}"
    done < "${wd}/.persona-orphans-ignore"
  fi

  entries="$(rpf_read_manifest "$manifest" 2>/dev/null)" || rc=$?
  if [ "$rc" -eq 3 ]; then
    printf 'warn%sRetired-persona manifest not shipped — cannot check for retired persona files%sExpected: %s (XACA-1918). Run: aiteamforge upgrade\n' "$tab" "$tab" "$manifest"
    return 0
  elif [ "$rc" -ne 0 ]; then
    printf 'warn%sRetired-persona manifest is invalid — cannot check for retired persona files%s%s failed validation (XACA-1918)\n' "$tab" "$tab" "$manifest"
    return 0
  fi
  if ! rpf_share_readable "$share"; then
    printf 'warn%sCannot read %s/personas — cannot check for retired persona files%s(XACA-1918)\n' "$tab" "$share" "$tab"
    return 0
  fi

  while IFS=$'\t' read -r ticket path; do
    [ -n "$path" ] || continue
    [ -f "${wd}/${path}" ] && [ ! -L "${wd}/${path}" ] || continue
    if rpf_cellar_ships "$share" "$path"; then
      n_kept=$((n_kept + 1)); kept="${kept}${kept:+, }${path}"
    else
      n_left=$((n_left + 1)); leftovers="${leftovers}${leftovers:+, }${path} (${ticket})"
    fi
  done <<EOF
$entries
EOF

  # Unlisted orphans, only for teams this release ships personas for (a team the
  # Cellar does not know is entirely the user's).
  for tdir in "$share"/personas/*/; do
    [ -d "$tdir" ] || continue
    t="$(basename "$tdir")"
    _rpf_valid_segment "$t" 0 || continue
    for sub in agents avatars; do
      [ -d "${share}/personas/${t}/${sub}" ] || continue
      [ -d "${wd}/${t}/personas/${sub}" ] || continue
      for f in "${wd}/${t}/personas/${sub}"/*; do
        [ -f "$f" ] || continue
        case "$sub:$f" in
          agents:*.md|avatars:*.png) ;;
          *) continue ;;
        esac
        rel="${t}/personas/${sub}/$(basename "$f")"
        case "$entries" in
          *"$tab$rel"|*"$tab$rel"$'\n'*) continue ;;
        esac
        rpf_cellar_ships "$share" "$rel" && continue
        if [ "$sub" = agents ]; then
          case "${nl}${ign}" in
            *"${nl}${rel}${nl}"*) n_ign=$((n_ign + 1)); ignored="${ignored}${ignored:+, }${rel}"; continue ;;
          esac
          n_orph=$((n_orph + 1)); orphans="${orphans}${orphans:+, }${rel}"
        else
          n_porph=$((n_porph + 1)); porph="${porph}${porph:+, }${rel}"
        fi
      done
    done
  done

  if [ "$n_left" -gt 0 ]; then
    printf 'warn%s%s retired persona file(s) still present in %s%s%s. Run: aiteamforge upgrade (prunes them, backup first)\n' \
      "$tab" "$n_left" "$wd" "$tab" "$leftovers"
  fi
  if [ "$n_kept" -gt 0 ]; then
    printf 'info%s%s retired persona file(s) kept because this release still ships their names: %s%s\n' \
      "$tab" "$n_kept" "$kept" "$tab"
  fi
  if [ "$n_orph" -gt 0 ]; then
    printf 'warn%s%s unlisted persona file(s) with no Cellar counterpart in %s (left alone)%s%s. Inspect: if a recast retired it, add it to the retired-persona manifest; if it is not yours, delete it by hand; if it is your own persona, add its path to %s/.persona-orphans-ignore\n' \
      "$tab" "$n_orph" "$wd" "$tab" "$orphans" "$wd"
  fi
  if [ "$n_ign" -gt 0 ]; then
    printf 'info%s%s persona file(s) marked as yours in .persona-orphans-ignore: %s%s\n' \
      "$tab" "$n_ign" "$ignored" "$tab"
  fi
  if [ "$n_porph" -gt 0 ]; then
    printf 'info%s%s unlisted avatar file(s) with no Cellar counterpart (left alone): %s%s\n' \
      "$tab" "$n_porph" "$porph" "$tab"
  fi
  if [ "$n_left" -eq 0 ] && [ "$n_orph" -eq 0 ]; then
    printf 'pass%sNo retired or orphan persona files in the working dir%s\n' "$tab" "$tab"
  fi
  return 0
}
