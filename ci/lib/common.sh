#!/usr/bin/env bash
# Shared helpers for ci-build.sh and release.sh.
#
# Everything IG-specific is derived from the checked-out repo's
# sushi-config.yaml, so the same scripts serve uz.dhp.core and
# uz.dhp.integrations (and any later DHP IG) unchanged.
#
# Everything the pipeline keeps between jobs lives under DHP_DATA on the runner
# host (default /srv/dhp); every path can be overridden individually.

# -E so the ERR trap below also fires inside functions and subshells.
set -Eeuo pipefail

# An unhandled failure under `set -e` leaves no trace at all, which cost one
# 17-minute build to diagnose. Name the command and the line before exiting.
trap 'rc=$?; [ $rc -eq 0 ] || printf "[%s] FAILED rc=%s at %s:%s: %s\n" \
      "$(date -u +%H:%M:%S)" "$rc" "${BASH_SOURCE[0]##*/}" "$LINENO" "$BASH_COMMAND" >&2' ERR

# ---------------------------------------------------------------- environment

DHP_DATA="${DHP_DATA:-/srv/dhp}"
IG_SRC="${IG_SRC:-${CI_PROJECT_DIR:-$PWD}}"    # checked-out IG repo
WEB_ROOT="${WEB_ROOT:-$DHP_DATA/webroot}"      # what the web server serves
PUBLISHER_CACHE="${PUBLISHER_CACHE:-$DHP_DATA/publisher-cache}"
PUBLISHER_JAR="${PUBLISHER_JAR:-$PUBLISHER_CACHE/publisher.jar}"
TXCACHE_SEED="${TXCACHE_SEED:-}"               # optional seed for input-cache/txcache
ZIPS_DIR="${ZIPS_DIR:-$DHP_DATA/zips}"         # -go-publish's release zips
SITE_URL="${SITE_URL:-https://dhp.uz}"         # what WEB_ROOT is served as
JAVA_HEAP="${JAVA_HEAP:--Xmx12g}"

# Local copy of the two scripts the HL7 history template hard-codes to
# hl7.org; vendored by setup-webroot.sh, linked by localise_history_scripts.
HIST_ASSETS_DIR="${HIST_ASSETS_DIR:-$WEB_ROOT/fhir/assets-hist}"

# go-publish prerequisites (set up by setup-webroot.sh)
PUBLICATION_DIR="${PUBLICATION_DIR:-$DHP_DATA/publication}"
IG_HISTORY="${IG_HISTORY:-$PUBLICATION_DIR/ig-history}"
IG_REGISTRY="${IG_REGISTRY:-$PUBLICATION_DIR/ig-registry}"
PUB_TEMPLATES="${PUB_TEMPLATES:-$PUBLICATION_DIR/templates}"
PUB_TEMP="${PUB_TEMP:-$PUBLICATION_DIR/temp}"

# Files release.sh deletes from every version folder after a release. Empty
# keeps them.
PRUNE_FILES="${PRUNE_FILES-full-ig.zip expansions.json expansions.xml package.db}"

# The FHIR package cache is the runner user's ~/.fhir, which is where both the
# publisher and SUSHI look by default. Nothing to configure.

log()  { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; exit 1; }
warn() { printf '[%s] WARNING: %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }

# jq is not optional: the QA gate, the package check and the idempotence checks
# all read JSON with it, and every one of them used to degrade to "unknown"
# (which the gate then treated as "clean") when jq was missing. Say so at the
# top rather than silently publishing an unvalidated build.
command -v jq >/dev/null 2>&1 || \
  die "jq is not on PATH - the QA gate and the package checks need it; install jq on the runner"

# ------------------------------------------------------------- config parsing

# Read a top-level scalar key out of sushi-config.yaml. Deliberately simple:
# only top-level "key: value" lines, comments and quotes stripped. No yq on the
# runner and none of the values we need are nested or multi-line.
#
# Order matters and used to be wrong (gotcha 18):
#   - a UTF-8 BOM makes the very first key unmatchable, so `id` came back empty
#     and the run died with "sushi-config.yaml has no id"
#   - a trailing CR defeats the `^"..."$` anchor below, so a CRLF file with
#     quoted values kept its quotes and the canonical check failed with a
#     message pointing at the canonical rather than at the line endings
#   - stripping `#` before the quotes truncates a quoted title at the first
#     `#` inside it, silently, and that value reaches package-list.json
# So: BOM and CR first, then quotes, and a comment is only a comment outside
# quotes. Block scalars (`>`/`|`) are still not supported - load_ig_config
# refuses them explicitly rather than publishing the literal `>-`.
sushi_get() {
  local key="$1" file="${2:-$IG_SRC/sushi-config.yaml}" raw
  raw="$(sed -e '1s/^\xEF\xBB\xBF//' -e 's/\r$//' "$file" \
         | sed -n "s/^${key}:[[:space:]]*//p" | sed -n 1p)"
  case "$raw" in
    '"'*)  raw="${raw#\"}";  raw="${raw%%\"*}"  ;;   # quoted: ends at the closing quote
    "'"*)  raw="${raw#\'}";  raw="${raw%%\'*}"  ;;
    *)     raw="$(printf '%s' "$raw" | sed 's/[[:space:]]*#.*$//')" ;;
  esac
  printf '%s' "$raw" | sed 's/[[:space:]]*$//'
  printf '\n'
}

# Populate IG_ID, IG_CANONICAL, IG_VERSION, IG_TITLE, IG_STATUS, IG_DEST,
# IG_WEB_DIR from the checked-out repo.
load_ig_config() {
  [ -f "$IG_SRC/sushi-config.yaml" ] || die "no sushi-config.yaml in $IG_SRC"

  IG_ID="$(sushi_get id)"
  IG_CANONICAL="$(sushi_get canonical)"
  IG_VERSION="$(sushi_get version)"
  IG_TITLE="$(sushi_get title)"
  IG_DESCRIPTION="$(sushi_get description)"
  IG_STATUS="$(sushi_get status)"

  [ -n "$IG_ID" ]        || die "sushi-config.yaml has no id"
  [ -n "$IG_CANONICAL" ] || die "sushi-config.yaml has no canonical"
  [ -n "$IG_VERSION" ]   || die "sushi-config.yaml has no version"

  # title and description are copied verbatim into publication-request.json and
  # from there into package-list.json, history.html and the entry proposed for
  # FHIR/ig-registry, so a value this parser got wrong is silent and permanent.
  # Block scalars (`title: >-` on its own line) yield the literal ">-"; an empty
  # value means the key is nested, wrapped or spelled differently. Refuse both.
  local name value
  for name in title description; do
    case "$name" in title) value="$IG_TITLE" ;; *) value="$IG_DESCRIPTION" ;; esac
    case "$value" in
      '') die "sushi-config.yaml has no readable top-level '$name:' - these scripts read simple scalars only" ;;
      '>'*|'|'*)
        die "'$name:' in sushi-config.yaml is a block scalar ($value) - write it on one line, these scripts read simple scalars only" ;;
    esac
  done

  # Canonical must live under the site the web root is served as, otherwise the
  # publish layout rules cannot place the IG.
  case "$IG_CANONICAL" in
    "$SITE_URL"/*) : ;;
    *) die "canonical $IG_CANONICAL is not under SITE_URL $SITE_URL" ;;
  esac

  IG_DEST="${IG_CANONICAL#$SITE_URL}"          # e.g. /fhir/core
  IG_WEB_DIR="$WEB_ROOT$IG_DEST"               # e.g. /srv/dhp/webroot/fhir/core

  log "IG            : $IG_ID"
  log "canonical     : $IG_CANONICAL"
  log "version       : $IG_VERSION"
  log "web directory : $IG_WEB_DIR"
}

# ------------------------------------------------------------------ publisher

# The version the jar itself reports, or "" if it cannot be run at all.
# No `| head -1`: head closes the pipe, grep dies of SIGPIPE and pipefail turns
# that into a silent exit (gotcha 6). `sed -n '1s/.../p'` reads to the end.
publisher_build_of() {
  java -jar "$1" -version 2>/dev/null \
    | grep -oE 'Version [0-9]+\.[0-9]+\.[0-9]+' | sed -n '1s/^Version //p' || true
}

# The tag of the newest HL7/fhir-ig-publisher release, or "" if GitHub cannot
# be reached. Read from where releases/latest redirects to rather than from the
# API, which allows 60 unauthenticated requests an hour per IP.
latest_publisher_release() {
  curl -fsSIL -o /dev/null -w '%{url_effective}' --max-time 30 \
       https://github.com/HL7/fhir-ig-publisher/releases/latest 2>/dev/null \
    | sed -n 's|^.*/releases/tag/\([^/]*\)$|\1|p' || true
}

# Put a publisher.jar in the repo's input-cache, re-downloading it only when the
# cached jar is missing, is not the wanted version, or PUBLISHER_REFRESH=1.
#
# PUBLISHER_VERSION is the release tag in HL7/fhir-ig-publisher (e.g. 3.0.5).
# Unset means the newest release, checked on every run: the jar used to be
# fetched once and then reused, which left dhp.uz on 2.3.4 a whole major version
# after 3.0 shipped. Tracking latest means a release is not reproducible from
# its tag and a publisher release can turn a green tag red overnight (same class
# as gotcha 8) - pin it to hold a version back.
prepare_publisher() {
  mkdir -p "$PUBLISHER_CACHE"
  local pinned="${PUBLISHER_VERSION:-}" want url refresh=0 cached=""
  want="$pinned"
  if [ -z "$want" ]; then
    want="$(latest_publisher_release)"
    [ -n "$want" ] || warn "could not look up the latest IG publisher release on GitHub, keeping the cached jar"
  fi
  if [ -n "$want" ]; then
    url="https://github.com/HL7/fhir-ig-publisher/releases/download/$want/publisher.jar"
  else
    url="https://github.com/HL7/fhir-ig-publisher/releases/latest/download/publisher.jar"
  fi
  [ -s "$PUBLISHER_JAR" ] || refresh=1
  [ "${PUBLISHER_REFRESH:-0}" = "1" ] && refresh=1
  if [ "$refresh" = "0" ] && [ -n "$want" ]; then
    cached="$(publisher_build_of "$PUBLISHER_JAR")"
    if [ "$cached" != "$want" ]; then
      log "cached publisher is ${cached:-unreadable}, want $want${pinned:+ (PUBLISHER_VERSION)}"
      refresh=1
    fi
  fi
  if [ "$refresh" = "1" ]; then
    log "downloading IG publisher${want:+ $want} to $PUBLISHER_JAR"
    curl -fsSL -o "$PUBLISHER_JAR.tmp" "$url"
    mv "$PUBLISHER_JAR.tmp" "$PUBLISHER_JAR"
  fi
  mkdir -p "$IG_SRC/input-cache"
  cp -f "$PUBLISHER_JAR" "$IG_SRC/input-cache/publisher.jar"

  PUBLISHER_BUILD="$(publisher_build_of "$PUBLISHER_JAR")"
  log "IG publisher  : ${PUBLISHER_BUILD:-unknown} ($(stat -c %s "$PUBLISHER_JAR") bytes)"

  # A jar truncated by a killed job or a full disk is a valid file of non-zero
  # length, so the refresh test above keeps reusing it. The version probe is the
  # only thing that notices - it used to end in `|| true` and carry on, and the
  # build then died 40 minutes later with an error pointing at _genonce.sh, or,
  # on the release path, after the gated build had already passed. Stop here.
  [ -n "$PUBLISHER_BUILD" ] || die \
    "$PUBLISHER_JAR does not report a version - it is truncated or not a jar. Delete it, or re-run with PUBLISHER_REFRESH=1"
  if [ -n "$want" ] && [ "$PUBLISHER_BUILD" != "$want" ]; then
    die "${pinned:+PUBLISHER_VERSION=}${pinned:-latest release is }$want but $PUBLISHER_JAR reports $PUBLISHER_BUILD"
  fi
}

# ---------------------------------------------------------------------- sushi

# The publisher runs SUSHI with --require-latest, so every build fails from the
# day a new SUSHI is released until the runner has it (3.21.0 on 2026-10-20).
# The pre-GitLab deploy ran `npm update -g fsh-sushi` before each build for the
# same reason.
prepare_sushi() {
  npm install -g fsh-sushi@latest >&2 || die "npm install -g fsh-sushi@latest failed, see npm's error above"
  SUSHI_BUILD="$(sushi --version 2>/dev/null | sed -n 's/^SUSHI v\([^ ]*\).*/\1/p' || true)"
  log "SUSHI         : ${SUSHI_BUILD:-unknown}"
}

# -go-publish clones and zips the whole source folder, so everything
# prepare_publisher and seed_txcache put in input-cache/ ends up in the release
# zip and in $PUB_TEMP: a 245 MB third-party binary and a terminology cache, for
# every release, on the same filesystem as the web root. The publisher itself is
# launched from $PUBLISHER_JAR in $PUBLISHER_CACHE, never from the tree, and
# the builds -go-publish starts are in-process, so the copy is only needed by
# _genonce.sh. Drop it once the gated build is done. (gotcha 19)
drop_publisher_from_source() {
  [ -f "$IG_SRC/input-cache/publisher.jar" ] || return 0
  log "removing input-cache/publisher.jar from the source tree ($(stat -c %s "$IG_SRC/input-cache/publisher.jar") bytes) so -go-publish does not clone and zip it"
  rm -f "$IG_SRC/input-cache/publisher.jar"
}

# A build against an empty terminology cache stalls for hours on tx.fhir.org
# lookups, so seed input-cache/txcache when a seed directory is available.
# -tx n/a is not an option: it crashes the publisher.
seed_txcache() {
  [ -n "$TXCACHE_SEED" ] || { log "no TXCACHE_SEED set, terminology cache starts cold"; return 0; }
  [ -d "$TXCACHE_SEED" ] || { log "TXCACHE_SEED $TXCACHE_SEED does not exist, skipping"; return 0; }
  mkdir -p "$IG_SRC/input-cache/txcache"
  if [ -z "$(ls -A "$IG_SRC/input-cache/txcache" 2>/dev/null)" ]; then
    log "seeding txcache from $TXCACHE_SEED ($(du -sh "$TXCACHE_SEED" | cut -f1))"
    cp -a "$TXCACHE_SEED/." "$IG_SRC/input-cache/txcache/"
  else
    log "txcache already populated, leaving it alone"
  fi
}

# The opposite of seed_txcache: make sure the build starts with no terminology
# cache at all, which is what -go-publish's own builds do (they run -resetTx,
# gotcha 1). A gate measured against a warm cache does not measure the build
# that ships - three of the first four published versions carry validation
# errors the gate never saw (gotcha 1a). Costs one cold terminology pass,
# ~15 min on these guides.
cold_txcache() {
  if [ -d "$IG_SRC/input-cache/txcache" ]; then
    log "clearing $IG_SRC/input-cache/txcache: the gated build runs cold, like -go-publish's own builds"
    rm -rf "${IG_SRC:?}/input-cache/txcache"
  else
    log "no terminology cache in the source tree, the gated build already starts cold"
  fi
}

# Copy the (grown) terminology cache back to the seed directory so the next
# pipeline run starts warm. Best effort.
save_txcache() {
  [ -n "$TXCACHE_SEED" ] || return 0
  [ -d "$IG_SRC/input-cache/txcache" ] || return 0
  mkdir -p "$TXCACHE_SEED" 2>/dev/null || true
  if [ ! -w "$TXCACHE_SEED" ]; then
    log "txcache seed $TXCACHE_SEED is not writable, not saving"
    return 0
  fi
  cp -a "$IG_SRC/input-cache/txcache/." "$TXCACHE_SEED/" 2>/dev/null || true
  log "txcache saved back to $TXCACHE_SEED ($(du -sh "$TXCACHE_SEED" | cut -f1))"
}

# ---------------------------------------------------------------------- build

# Build with the repo's own _genonce.sh, which runs SUSHI internally.
# _genonce.sh hard-exports JAVA_TOOL_OPTIONS="-Xms6g -Xmx12g", so the heap is
# capped through _JAVA_OPTIONS, which the JVM applies after JAVA_TOOL_OPTIONS.
# Both guides moved it from the repo root to scripts/ on 2026-11-26; tags from
# before that still have it at the root. It resolves input-cache/ and the IG
# against the working directory, so it runs from the repo root either way.
run_genonce() {
  local log_file="${1:-$IG_SRC/build.log}"
  shift || true
  # _genonce.sh forwards "$*" to the publisher, so extra arguments land there.
  local extra=( "$@" )
  export _JAVA_OPTIONS="${_JAVA_OPTIONS:-} $JAVA_HEAP"
  # A reused checkout can still hold output/ from a different version, and
  # -go-publish clones and zips the whole source folder, stale files included.
  if [ "${CLEAN_OUTPUT:-1}" = "1" ] && [ -d "$IG_SRC/output" ]; then
    log "clearing stale $IG_SRC/output"
    rm -rf "${IG_SRC:?}/output"
  fi
  local genonce
  if [ -f "$IG_SRC/scripts/_genonce.sh" ]; then
    genonce=scripts/_genonce.sh
  elif [ -f "$IG_SRC/_genonce.sh" ]; then
    genonce=_genonce.sh
  else
    die "no _genonce.sh in $IG_SRC/scripts or $IG_SRC"
  fi
  log "building with ./$genonce ${extra[*]:-} (log: $log_file)"
  local start; start=$(date +%s)
  chmod +x "$IG_SRC/$genonce"
  ( cd "$IG_SRC" && "./$genonce" "${extra[@]}" ) >"$log_file" 2>&1 || {
    tail -60 "$log_file" >&2
    die "$genonce failed, see $log_file"
  }
  log "build finished in $(( ($(date +%s) - start) / 60 ))m$(( ($(date +%s) - start) % 60 ))s"
}

# Errors/warnings from the build's QA output, for notifications and for the
# job log. Prints "errors warnings", or "? ?" if they cannot be determined.
#
# Read qa.json, not qa.html: qa.html carries the counts inside prose that has
# changed shape between publisher versions, and a grep that stops matching
# silently reports zero errors - which would let a broken build be published.
# qa.json has them as numbers and is also what -go-publish itself reads.
qa_counts() {
  local qaj="$IG_SRC/output/qa.json"
  [ -f "$qaj" ] || { echo "? ?"; return 0; }
  local out
  out="$(jq -r 'if (.errs|type) == "number" and (.warnings|type) == "number"
                then "\(.errs) \(.warnings)" else "? ?" end' "$qaj" 2>/dev/null || true)"
  echo "${out:-? ?}"
}

# Is the QA gate on? Off by default, and that is a decision rather than an
# oversight: the GitHub side already enforces its own error and warning limits
# on every pull request and every release, so gating here too would stop a
# publication for something that has already been reviewed and accepted
# upstream, in a pipeline whose job is to publish what upstream approved.
#
# The switch stays, per project or per run, for the case where this pipeline is
# the only check - a repository without the GitHub workflows, or a deliberately
# strict release.
#
# Which values mean what is the other half of this: the only value that used to
# enable the gate was the literal "1", so FAIL_ON_QA_ERRORS=true, set by an
# admin who believed they were hardening the pipeline, disabled it for every
# build and every release of that project, invisibly. Accept the words an
# operator will reach for as "off", and treat anything else - including a typo -
# as "on", so a mistake in the value leaves the gate on rather than off.
qa_gate_enabled() {
  local v="${FAIL_ON_QA_ERRORS:-0}"
  case "${v,,}" in
    0|false|no|off) return 1 ;;
    *)              return 0 ;;
  esac
}

# Report the QA counts, and apply the gate if it is on. $1 is the error count
# from qa_counts, $2 what refusing would mean.
#
# "?" is not "clean". qa_counts returns it when qa.json is absent, truncated,
# has renamed fields or non-numeric counts. With the gate on that is fatal - an
# unreadable report used to publish as readily as a clean one, which is the hole
# gotcha 10 was written to close, re-opened from the other side. With the gate
# off nothing here can refuse, so it is a loud warning instead: the counts in
# the job log are the only place anyone will see them, and "?" has to look
# different from "0".
qa_gate() {
  local errs="$1" what="$2"
  if ! qa_gate_enabled; then
    if [ "$errs" = "?" ]; then
      warn "the QA counts in $IG_SRC/output/qa.json could not be read (absent, truncated, or 'errs'/'warnings' are not numbers)"
      warn "  the QA gate is off (FAIL_ON_QA_ERRORS=${FAIL_ON_QA_ERRORS:-0}), so this does not stop the $what - but nothing here has checked the build"
      warn "  read the published qa.html, and set FAIL_ON_QA_ERRORS=1 if this pipeline is meant to be the check"
    elif [ "$errs" != "0" ]; then
      warn "the build reports $errs QA errors and the QA gate is off (FAIL_ON_QA_ERRORS=${FAIL_ON_QA_ERRORS:-0}), so the $what goes ahead"
      warn "  the error limits are enforced on the GitHub side; set FAIL_ON_QA_ERRORS=1 to gate here as well"
    else
      log "QA gate off (FAIL_ON_QA_ERRORS=${FAIL_ON_QA_ERRORS:-0}), and the build is clean anyway"
    fi
    return 0
  fi
  if [ "$errs" = "?" ]; then
    die "the QA counts in $IG_SRC/output/qa.json could not be read (absent, truncated, or 'errs'/'warnings' are not numbers) - refusing to $what"
  fi
  [ "$errs" = "0" ] || die "build produced $errs QA errors, refusing to $what"
}

# The publisher does not derive the destination folder from the canonical, it
# derives it from publish-setup.json's layout rule - "/fhir/{3}", where {3} is
# the third dot-separated part of the package id. IG_WEB_DIR comes from the
# canonical instead. They agree for uz.dhp.core and uz.dhp.integrations; for a
# future uz.dhp.core.v2 they would not, and every idempotence check here would
# read one directory while the publisher wrote another.
assert_layout_rule() {
  local setup="$WEB_ROOT/publish-setup.json"
  [ -f "$setup" ] || return 0
  local rule
  # `.npm as $n` first: inside test()'s argument the input is the piped $id, not
  # the rule, so a plain `.npm` there is an index of a string and jq aborts.
  # Nothing is swallowed here - a jq failure has to be a failure, or this check
  # degrades into the warning it exists to replace.
  rule="$(jq -r --arg id "$IG_ID" '
      [ .["layout-rules"][]?
        | select(.npm as $n
                 | $id | test("^" + ($n | gsub("\\."; "\\.") | gsub("\\*"; ".*")) + "$")) ]
      | if length == 0 then "" else "\(.[0].canonical)\t\(.[0].destination)" end' \
      "$setup")" || die "could not read the layout-rules from $setup - is it valid JSON?"
  if [ -z "$rule" ]; then
    warn "no layout rule in $setup matches $IG_ID - -go-publish will refuse the publication"
    return 0
  fi
  local canon="${rule%%$'\t'*}" dest="${rule#*$'\t'}" i
  local parts=()
  local IFS='.'
  read -r -a parts <<<"$IG_ID"
  unset IFS
  for i in "${!parts[@]}"; do
    canon="${canon//\{$((i+1))\}/${parts[$i]}}"
    dest="${dest//\{$((i+1))\}/${parts[$i]}}"
  done
  [ "$canon" = "$IG_CANONICAL" ] || die \
    "publish-setup.json puts $IG_ID at $canon, but sushi-config.yaml says the canonical is $IG_CANONICAL - fix one of them before publishing"
  [ "$WEB_ROOT$dest" = "$IG_WEB_DIR" ] || die \
    "publish-setup.json puts $IG_ID in $WEB_ROOT$dest, but the canonical implies $IG_WEB_DIR - the checks here and the publisher would use different folders"
  log "layout rule   : $IG_ID -> $canon ($WEB_ROOT$dest)"
}

# Warn when the built package depends on a sibling DHP package version this site
# does not publish: a client that resolves dependencies from $SITE_URL will not
# find it and has to fall back to packages.fhir.org. Never fatal - an old tag
# legitimately depends on a core version that was never published here, which is
# exactly the situation on the site today (integrations 0.9.0 -> core 0.9.0).
check_site_dependencies() {
  local tgz="$IG_SRC/output/package.tgz" meta prefix dep ver seg pl
  [ -f "$tgz" ] || return 0
  meta="$(tar -xzOf "$tgz" package/package.json 2>/dev/null || true)"
  [ -n "$meta" ] || return 0
  # Siblings are the packages the site's layout rule covers, i.e. the ones that
  # share this guide's first two id segments (uz.dhp.*).
  prefix="$(printf '%s' "$IG_ID" | cut -d. -f1-2)."
  while IFS=$'\t' read -r dep ver; do
    [ -n "$dep" ] || continue
    seg="$(printf '%s' "$dep" | cut -d. -f3)"
    pl="$WEB_ROOT/fhir/$seg/package-list.json"
    if [ -f "$pl" ] && jq -e --arg v "$ver" '.list[]? | select(.version == $v)' "$pl" >/dev/null 2>&1; then
      log "dependency    : $dep#$ver is published at $SITE_URL/fhir/$seg/$ver/"
    else
      warn "$IG_ID#$IG_VERSION depends on $dep#$ver, which $SITE_URL does not publish"
      warn "  a client resolving dependencies from $SITE_URL will not find it; it will only work by falling back to packages.fhir.org"
      warn "  publish $dep#$ver to this site, or release against a version that is published"
    fi
  done < <(printf '%s' "$meta" \
           | jq -r --arg p "$prefix" '.dependencies // {} | to_entries[]
                                      | select(.key | startswith($p)) | "\(.key)\t\(.value)"')
}

# Broken links are not counted in qa.json - they are the first number on the
# "Build Errors :" line at the top of qa.txt. Worth reporting separately,
# because a single bad argument can add one to every page in the guide.
broken_links() {
  local qat="${1:-$IG_SRC/output}/qa.txt"
  [ -f "$qat" ] || { echo "?"; return 0; }
  local n
  # `{p;q}` rather than `| head -1`: head closes the pipe, sed dies of SIGPIPE
  # and pipefail turns that into a failed job (gotchas 6 and 15).
  n="$(sed -n 's/^ *Build Errors *: *\([0-9]*\).*/\1/p;/^ *Build Errors *:/q' "$qat")"
  echo "${n:-?}"
}

# Confirm the built package really is <id>#<version>, the same check the
# GitHub release workflow makes before it publishes anything.
verify_package() {
  local want_id="$1" want_version="$2"
  local tgz="$IG_SRC/output/package.tgz"
  [ -f "$tgz" ] || die "output/package.tgz was not produced"
  local meta name ver
  meta="$(tar -xzOf "$tgz" package/package.json)"
  name="$(echo "$meta" | jq -r .name)"
  ver="$(echo "$meta" | jq -r .version)"
  log "built package : $name#$ver"
  [ "$name" = "$want_id" ] || die "built package id $name != $want_id"
  [ "$ver" = "$want_version" ] || die "built package version $ver != $want_version"
}

# ------------------------------------------------------------------- deploy

# $WEB_ROOT is created by setup-webroot.sh and never here: a job whose DHP_DATA
# points somewhere empty must stop, not `mkdir -p` a fresh web root that nothing
# serves and go green.
require_web_root() {
  local wr="${WEB_ROOT%/}"
  [ -n "$wr" ] || die "WEB_ROOT is empty"
  [ -d "$wr" ] || die "$wr does not exist - run setup-webroot.sh, or check DHP_DATA on the runner"
  [ -w "$wr" ] || die "$wr is not writable by $(id -un) - the runner user has to own the web root"
  [ -f "$wr/publish-setup.json" ] || die "$wr has no publish-setup.json - run setup-webroot.sh first"
  log "web root      : $wr"
}

# Serialise everything that writes the web root. `resource_group: dhp-webroot`
# only serialises within one project, and core is serialised against
# integrations by `concurrent = 1` on the runner - one line in a file the admins
# own, invisible from the pipeline, and broken without warning by registering a
# second runner with the `dhp` tag. The shared site files (package-feed.xml,
# publication-feed.xml, package-registry.json) are rewritten by every release,
# so two concurrent releases would interleave read-modify-write and lose one
# guide's entry. Put the mutex on the resource instead. (gotcha 20)
#
# The lock is held for the life of the script through fd 9, so it is released
# whatever happens to the job, including SIGKILL.
lock_web_root() {
  local lockfile="$WEB_ROOT/.publish.lock" wait="${WEB_LOCK_WAIT:-21600}"
  if ! command -v flock >/dev/null 2>&1; then
    warn "flock is not installed - web-root writes are serialised only by the runner's concurrent = 1"
    return 0
  fi
  mkdir -p "$WEB_ROOT" 2>/dev/null || true
  exec 9>"$lockfile" || die "cannot create the lock file $lockfile - is $WEB_ROOT writable?"
  if ! flock -n 9; then
    log "another publish is holding $lockfile, waiting up to ${wait}s"
    flock -w "$wait" 9 || die "gave up after ${wait}s waiting for $lockfile - another publish is still running"
  fi
  log "web-root lock : $lockfile"
}

# Empty the publisher's scratch space. -go-publish never does it: it leaves two
# build folders per version and one copy of the guide's web folder per day, about
# 60 GB for one integrations release.
clear_pub_temp() {
  local d
  for d in "${PUB_TEMP:?}/ig-builds" "${PUB_TEMP:?}/web-root"; do
    [ -e "$d" ] || continue
    log "clearing $d ($(du -sh "$d" 2>/dev/null | cut -f1))"
    rm -rf "$d" || warn "could not clear $d"
  done
}

# Delete a finished build from the checkout, about 12 GB, which GitLab would
# keep until the guide's next job. The QA report stays for the job artifacts,
# and qa.json and package.tgz are all -go-publish reads from output/.
trim_build() {
  [ -d "$IG_SRC/output" ] || [ -d "$IG_SRC/temp" ] || return 0
  log "trimming the finished build in $IG_SRC"
  rm -rf "${IG_SRC:?}/temp" || warn "could not delete $IG_SRC/temp"
  [ -d "$IG_SRC/output" ] || return 0
  find "$IG_SRC/output" -mindepth 1 -maxdepth 1 ! -name 'qa.*' ! -name package.tgz -exec rm -rf {} + \
    || warn "could not trim $IG_SRC/output"
}

# The published version folders whose full-ig.zip was pruned, one per line. One
# that is only a stand-in counts as pruned: a killed release leaves those.
versions_without_zip() {
  local d
  for d in "$IG_WEB_DIR"/*/; do
    [[ "$(basename "$d")" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    [ -n "$(find -L "${d}full-ig.zip" -size +8k 2>/dev/null)" ] || printf '%s\n' "${d%/}"
  done
}

# -go-publish builds a new full-ig.zip, about 0.5 GB, for every version without
# one of over 2000 bytes, in temp and in the web root, and then the prune step
# deletes them all. A small stand-in makes it skip that.
add_zip_stand_ins() {
  local d
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    rm -f "$d/full-ig.zip"
    head -c 4096 /dev/zero > "$d/full-ig.zip"
  done <<<"$(versions_without_zip)"
}

# Releases, rollbacks and ci-builds start with this, because a killed release
# leaves its stand-ins on the site.
remove_zip_stand_ins() {
  local d
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    rm -f "$d/full-ig.zip" || warn "could not delete the stand-in $d/full-ig.zip"
  done <<<"$(versions_without_zip)"
}

prunes_full_ig_zip() {
  case " $PRUNE_FILES " in *" full-ig.zip "*) return 0 ;; esac
  return 1
}

# Disk usage of a path in KB, 0 if it does not exist.
kb_of() {
  local kb=""
  if [ -e "$1" ]; then
    kb="$(du -skD "$1" 2>/dev/null | awk '{print $1}')" || true
  fi
  echo "${kb:-0}"
}

# Die unless the filesystem holding a path has the given number of KB free.
require_free_space() {
  local path="$1" need_kb="$2" what="$3" free_kb
  free_kb="$(df -Pk "$path" | awk 'NR==2{print $4}')"
  case "$free_kb" in
    ''|*[!0-9]*) warn "could not read the free space at $path, skipping the check"; return 0 ;;
  esac
  local free_gb=$(( free_kb / 1048576 )) need_gb=$(( (need_kb + 1048575) / 1048576 ))
  log "free space    : ${free_gb}G at $path, needs about ${need_gb}G ($what)"
  [ "$free_kb" -ge "$need_kb" ] || die \
    "only ${free_gb}G free at $path, this release needs about ${need_gb}G there ($what). Free space, move PUB_TEMP to a bigger filesystem, or set NEED_TEMP_GB and NEED_WEB_GB if the estimate is wrong"
}

# Refuse to start a release that cannot finish. Running out of disk in the final
# copy into the web root leaves a version folder and a package-list.json entry
# for a publication that is not there, which release.sh then refuses to re-run.
#
# What -go-publish writes, all of it on disk at once by the end:
#   $PUB_TEMP  two copies of the build folder, the guide's whole web folder, and
#              the new version
#   $WEB_ROOT  the new version
#   $ZIPS_DIR  a zip of the build folder, about three full-ig.zip
# and in both web folders a new full-ig.zip for every version without one, unless
# add_zip_stand_ins prevents that. A first release also writes the guide's root
# copy.
#
# The size of the build comes from measure_build. Before the pre-build it counts
# as nothing, so that call only catches a disk that is hopelessly full. The three
# paths are normally on one filesystem, so needs are added up per filesystem.
BUILD_KB=0 OUTPUT_KB=0 ZIP_KB=0
measure_build() {
  BUILD_KB="$(kb_of "$IG_SRC")"
  OUTPUT_KB="$(kb_of "$IG_SRC/output")"
  ZIP_KB="$(kb_of "$IG_SRC/output/full-ig.zip")"
}

require_release_space() {
  local web zip="$ZIP_KB" unzipped=0 copies=1
  web="$(kb_of "$IG_WEB_DIR")"
  [ "$zip" != "0" ] || zip="$(kb_of "$IG_WEB_DIR/full-ig.zip")"
  [ -f "$IG_WEB_DIR/index.html" ] || copies=2
  prunes_full_ig_zip || unzipped="$(versions_without_zip | wc -l)"

  local new=$(( copies * OUTPUT_KB + unzipped * zip ))
  local temp_kb=$(( (2 * BUILD_KB + web + new) * 105 / 100 )) web_kb=$(( new * 105 / 100 ))
  local -A need=() at=() what=()
  local name path kb dev
  # Bash skips the rest of the function on a bad number, set -e or not.
  for name in NEED_TEMP_GB NEED_WEB_GB; do
    [[ "${!name:-0}" =~ ^[0-9]+$ ]] || die "$name='${!name}' is not a whole number of GB"
  done
  [ -z "${NEED_TEMP_GB:-}" ] || temp_kb=$(( 10#$NEED_TEMP_GB * 1048576 ))
  [ -z "${NEED_WEB_GB:-}" ]  || web_kb=$(( 10#$NEED_WEB_GB * 1048576 ))

  while read -r name kb path; do
    mkdir -p "$path"
    dev="$(stat -Lc %d "$path")"
    need[$dev]=$(( ${need[$dev]:-0} + kb ))
    at[$dev]="${at[$dev]:-$path}"
    what[$dev]="${what[$dev]:+${what[$dev]} + }$name $(( (kb + 1048575) / 1048576 ))G"
  done <<EOT
temp $temp_kb $PUB_TEMP
web $web_kb $WEB_ROOT
zips $(( 3 * zip )) $ZIPS_DIR
EOT
  for dev in "${!need[@]}"; do
    require_free_space "${at[$dev]}" "${need[$dev]}" "${what[$dev]}"
  done
}

# Replace a directory with new content without ever leaving a half-written or
# stale-file state visible: stage outside the served tree, then swap directories.
#
# Staging used to be $parent/.<base>.new.$$, i.e. inside $IG_WEB_DIR, which
# nginx serves. A failed copy left the whole multi-GB tree there - and the most
# likely reason for the copy to fail is the disk being full in the first place.
# Nothing collected it either: the cleanup only named the current pid. It now
# stages under $WEB_ROOT/.staging (same filesystem, so the swap is still a
# rename), and sweeps both locations on entry. (gotcha 21)
#
# Still two renames, not a symlink swap: -go-publish copies its working root
# over the web root with a plain directory copy, and how that behaves when a
# published path is a symlink is unverified. The window between the renames is
# two syscalls wide and the next run repairs it (see below).
atomic_swap_dir() {
  local src="$1" dest="$2"
  local parent; parent="$(dirname "$dest")"
  local base;   base="$(basename "$dest")"
  local stage_root="${STAGING_DIR:-$WEB_ROOT/.staging}"
  local staging="$stage_root/${base}.new.$$"
  local old="$stage_root/${base}.old.$$"

  mkdir -p "$parent" "$stage_root"

  local leftovers=() d
  shopt -s nullglob
  leftovers=( "$stage_root/${base}".old.* "$parent/.${base}".old.* )
  shopt -u nullglob

  # A job killed between the two renames leaves the live directory parked as
  # <base>.old.<pid> and nothing at $dest - the site 404s until someone notices.
  # Put it back rather than sweeping it away, so the window closes itself.
  if [ ! -d "$dest" ] && [ ${#leftovers[@]} -gt 0 ]; then
    warn "$dest is missing and ${leftovers[0]} is parked next to it"
    warn "  a previous swap was killed between its two renames; restoring the old build"
    mv "${leftovers[0]}" "$dest"
  fi

  shopt -s nullglob
  for d in "$stage_root/${base}".new.* "$stage_root/${base}".old.* \
           "$parent/.${base}".new.*    "$parent/.${base}".old.* ; do
    [ -e "$d" ] || continue
    log "sweeping stale staging tree $d ($(du -sh "$d" 2>/dev/null | cut -f1))"
    rm -rf "$d"
  done
  shopt -u nullglob

  mkdir -p "$staging"
  # -a preserves times so unchanged files keep their mtimes; --delete is
  # irrelevant here because staging starts empty.
  cp -a "$src/." "$staging/"

  if [ -d "$dest" ]; then
    mv "$dest" "$old"
  fi
  mv "$staging" "$dest"
  rm -rf "$old"
}

# The publish box is written by the publisher, not by us. A plain build produces
# "<title> - Local Development build (vX) built by the FHIR Build Tools", which
# is wrong for something served at a public ci-build URL. Passing
# -auto-ig-build makes it emit the continuous-build statement instead, and the
# publisher has that phrase translated for every language the guide builds.
#
# This only confirms the result, since getting it wrong is silent: the page
# still has a publish box, it just says the wrong thing.
# $2, optional: the URL that was passed to -repo, so the box can be checked
# against what was actually asked for rather than against a guess.
check_ci_publish_box() {
  local dir="$1" expect="${2:-}" page="$1/en/index.html"
  [ -f "$page" ] || page="$dir/index.html"
  [ -f "$page" ] || { log "no page to check the publish box on"; return 0; }

  # Cut the box out with bash string operations rather than a regex. The
  # publisher sometimes emits it on one long line and sometimes wraps it, and
  # it may prefix the text with a line-number anchor, so a line-oriented grep
  # with a fixed character window finds the opening tag but can stop short of
  # the links inside. Flattening the page and matching `.\{0,4000\}` against
  # the resulting single half-megabyte line is worse still - grep takes minutes
  # over it. `${var#...}` has neither problem.
  local html box=""
  html=$(< "$page")
  html=${html//$'\n'/ }
  if [ "${html#*<p id=\"publish-box\">}" != "$html" ]; then
    box=${html#*<p id=\"publish-box\">}
    box="<p id=\"publish-box\">${box%%</p>*}"
  fi
  log "publish box: ${box:0:260}"

  case "$box" in
    *"Publish Box goes here"*)
      die "the publish box is still the template placeholder - the build did not fill it in" ;;
    *"Local Development build"*)
      die "the publish box says 'Local Development build' - -auto-ig-build did not take effect" ;;
    "")
      die "no publish box found in $page" ;;
  esac

  # The box cites -repo as <a href='...'>, using the value as both the href and
  # the link text. A value without a scheme becomes a relative link that is
  # broken on every page in the guide, so catch it here rather than in ten
  # thousand lines of qa.txt.
  #
  # No pipeline here on purpose: `grep ... | head -1 | sed ...` fails the whole
  # job under `set -e` plus pipefail the moment grep matches nothing, which is
  # how this check broke a build that was otherwise perfectly good (gotcha 15).
  #
  # Both quote styles, in one alternation so whichever link comes first wins.
  # The phrase in rendering-phrases.properties is written `<a href=''{3}''>`,
  # which MessageFormat renders with single quotes, and whether they survive to
  # the published page depends on which fragment the release header went
  # through - the integrations ci-build comes out with double quotes and the
  # core one with single. A check that only knew about double quotes would go
  # quietly blind on half the builds.
  local href=""
  if [[ "$box" =~ href=(\"[^\"]*\"|\'[^\']*\') ]]; then
    href="${BASH_REMATCH[1]}"
    href="${href:1:${#href}-2}"
  fi

  if [ -n "$expect" ] && [ "$href" = "$expect" ]; then
    log "publish box source link: $href"
    return 0
  fi

  case "$href" in
    "")
      # Not fatal. The three checks above already prove the box says the right
      # thing; a missing link is worth knowing about but not worth throwing
      # away an hour of build.
      log "WARNING: no link found in the publish box - check $page by hand" ;;
    http://*|https://*)
      if [ -n "$expect" ]; then
        log "WARNING: publish box cites $href, not the $expect passed to -repo"
      else
        log "publish box source link: $href"
      fi ;;
    *)
      die "the publish box cites '$href' as its source, which is not an absolute URL - pass -repo a full URL" ;;
  esac
}

# The HL7 history template hard-codes two script tags to https://hl7.org/fhir/,
# and -go-publish writes them into every history.html it generates. The history
# page is the landing page of each guide, so on a site meant to work inside the
# MOH network it is the one page that silently degrades when hl7.org is
# unreachable: the version table is built by history.js, so without it the page
# renders its header and nothing else.
#
# setup-webroot.sh vendors both files into $HIST_ASSETS_DIR once; this points
# the two tags at that copy. Two lines, rewritten after every publication
# because -go-publish regenerates history.html each time.
#
# Deliberately narrow: only $IG_WEB_DIR/history.html, only those two src
# values. qa-tx.html and searchform.html carry the same URLs but are publisher
# artefacts nothing links to (see the rejected findings in NOTES.md).
localise_history_scripts() {
  local page="${1:-$IG_WEB_DIR/history.html}" rel
  [ -f "$page" ] || { warn "no $page to localise the history scripts in"; return 0; }
  if [ ! -s "$HIST_ASSETS_DIR/history.js" ] || [ ! -s "$HIST_ASSETS_DIR/history-cm.js" ]; then
    warn "$HIST_ASSETS_DIR does not hold history.js and history-cm.js - leaving $page pointing at hl7.org. Re-run setup-webroot.sh with network access to vendor them"
    return 0
  fi
  # Relative, not site-absolute: the destination folder comes from the
  # publish-setup.json layout rule and is not guaranteed to be two deep.
  rel="$(realpath -m --relative-to="$(dirname "$page")" "$HIST_ASSETS_DIR" 2>/dev/null || echo)"
  [ -n "$rel" ] || { warn "cannot work out a relative path from $page to $HIST_ASSETS_DIR"; return 0; }
  sed -i \
    -e "s#https://hl7\.org/fhir/history-cm\.js#$rel/history-cm.js#g" \
    -e "s#https://hl7\.org/fhir/history\.js#$rel/history.js#g" \
    "$page"
  if grep -q 'hl7\.org/fhir/history' "$page"; then
    warn "$page still references hl7.org/fhir/history*.js after the rewrite - the template markup changed"
  else
    log "history scripts in $page now load from $rel/"
  fi
}

# ----------------------------------------------------------------- rollback
#
# The newest published version according to package-list.json, by `sort -V`.
# "current" is the ci-build entry, not a version, so it is excluded.
newest_published() {
  local pl="${1:-$IG_WEB_DIR/package-list.json}"
  [ -f "$pl" ] || return 0
  jq -r '[.list[]?.version | select(. != "current")] | .[]' "$pl" 2>/dev/null \
    | sort -V | tail -1
}

# package-list.json is read by four checks here and by -go-publish itself, and a
# malformed one used to fail quietly in different ways in each of them (a first
# release would lose its title, ci-build, category and registry fields because
# an empty jq result left FIRST=false). Say so once, loudly.
require_valid_package_list() {
  local pl="${1:-$IG_WEB_DIR/package-list.json}"
  [ -f "$pl" ] || return 0
  jq -e . "$pl" >/dev/null 2>&1 || die \
    "$pl is not valid JSON - the publication history of this guide lives in that file; fix or restore it before publishing"
  # Valid JSON is not enough: `{}` passes jq and then every `.list[]?` in here
  # yields nothing, which reads as "nothing has been published yet".
  jq -e '(.list | type) == "array"' "$pl" >/dev/null 2>&1 || die \
    "$pl has no \"list\" array - it is not a package-list.json; fix or restore it before publishing"
}

# Undo a publication from the web root: the version folder, its entry in
# package-list.json, its item in the two site feeds, and its trace in
# package-registry.json. Used by release-rollback.sh and by release.sh under
# ALLOW_REPUBLISH=1, for the one case that has no other way out - a -go-publish
# that was interrupted after it started writing the web root.
#
# It does not touch ig-history, the ig-registry clone or $ZIPS_DIR: the first
# two are re-derived on the next publication, and a stale zip is harmless.
rollback_version() {
  local version="$1"
  local pl="$IG_WEB_DIR/package-list.json"
  local removed=0

  require_valid_package_list "$pl"

  log "rolling back $IG_ID#$version from $WEB_ROOT:"
  [ -d "$IG_WEB_DIR/$version" ] && \
    log "  remove directory     $IG_WEB_DIR/$version ($(du -sh "$IG_WEB_DIR/$version" 2>/dev/null | cut -f1))"
  [ -f "$pl" ] && \
    log "  drop the $version entry from $pl"
  log "  drop the $version item from $WEB_ROOT/package-feed.xml and $WEB_ROOT/publication-feed.xml"
  log "  recompute $IG_ID in $WEB_ROOT/package-registry.json"

  if [ -d "$IG_WEB_DIR/$version" ]; then
    rm -rf "${IG_WEB_DIR:?}/${version:?}"
    removed=$((removed+1))
  fi

  if [ -f "$pl" ]; then
    # Drop the entry, then hand `current` to the newest remaining version, so
    # history.html and the registry do not end up with no current release.
    local keep newest
    keep="$(jq --arg v "$version" '.list |= map(select(.version != $v))' "$pl")"
    newest="$(printf '%s' "$keep" | jq -r '[.list[]?.version | select(. != "current")] | .[]' | sort -V | tail -1)"
    printf '%s' "$keep" \
      | jq --arg n "$newest" '.list |= map(if .version == $n and $n != "" then .current = true
                                           elif .version != "current" then del(.current) else . end)' \
      > "$pl.tmp"
    mv "$pl.tmp" "$pl"
    log "  package-list.json now lists: $(jq -r '[.list[]?.version] | join(", ")' "$pl")"
  fi

  local feed
  for feed in "$WEB_ROOT/package-feed.xml" "$WEB_ROOT/publication-feed.xml"; do
    [ -f "$feed" ] || continue
    python3 - "$feed" "$IG_CANONICAL/$version/" <<'PY'
import re, sys
path, prefix = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8").read()
kept, dropped = [], 0
pos = 0
out = []
for m in re.finditer(r"[ \t]*<item>.*?</item>\n?", text, re.S):
    item = m.group(0)
    if prefix in item:
        out.append(text[pos:m.start()])
        pos = m.end()
        dropped += 1
out.append(text[pos:])
if dropped:
    open(path, "w", encoding="utf-8").write("".join(out))
print("  %s: dropped %d item(s)" % (path, dropped), file=sys.stderr)
PY
  done

  # package-registry.json is derived from the per-guide package-list.json files,
  # so recompute this guide's entry from the file we just rewrote rather than
  # guessing. `publisher.jar -generate-package-registry <web root>` rebuilds the
  # whole file if you would rather have the publisher do it.
  local reg="$WEB_ROOT/package-registry.json"
  if [ -f "$reg" ]; then
    local newest_now latest_path latest_date
    newest_now="$(newest_published "$pl")"
    if [ -z "$newest_now" ]; then
      jq --arg pid "$IG_ID" '.packages |= map(select(.["package-id"] != $pid))' "$reg" > "$reg.tmp"
    else
      latest_path="$(jq -r --arg v "$newest_now" '[.list[]? | select(.version == $v)][0].path // ""' "$pl")"
      latest_date="$(jq -r --arg v "$newest_now" '[.list[]? | select(.version == $v)][0].date // ""' "$pl")"
      jq --arg pid "$IG_ID" --arg v "$newest_now" --arg p "$latest_path" --arg d "$latest_date" \
         --argjson n "$(jq '[.list[]?.version | select(. != "current")] | length' "$pl")" '
         .packages |= map(if .["package-id"] == $pid
                          then .["version-count"] = $n
                             | .latest    = {version: $v, date: $d, path: $p}
                             | .milestone = {version: $v, date: $d, path: $p}
                          else . end)' "$reg" > "$reg.tmp"
    fi
    mv "$reg.tmp" "$reg"
    log "  package-registry.json recomputed for $IG_ID"
  fi

  log "rollback of $IG_ID#$version finished"
}

notify() {
  command -v notify-send >/dev/null 2>&1 && notify-send "$@" || true
}
