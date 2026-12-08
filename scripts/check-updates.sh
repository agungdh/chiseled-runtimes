#!/usr/bin/env bash
set -euo pipefail

# Check the pinned runtime versions in every Dockerfile against upstream.
# By default this script only reports; with --apply it also rewrites the
# version and checksum ARGs in place.
#
# Usage:
#   ./scripts/check-updates.sh
#   ./scripts/check-updates.sh --apply
#   ./scripts/check-updates.sh --help
#
# Exit status:
#   0  all pinned versions are up to date (or the updates were applied)
#   1  updates are available (check mode only)
#   2  usage error
#   3  one or more checks failed
#
# Sources:
#   chisel   -> latest stable release on GitHub (canonical/chisel)
#   Bun      -> latest stable Bun <major> release on GitHub (oven-sh/bun)
#   Node.js  -> latest release of the same major from nodejs.org/dist/index.json
#   Java     -> latest Liberica release for the same feature version that ships
#               a plain JRE tarball (bell-sw/Liberica); CRaC-only builds skipped
#
# Set GITHUB_TOKEN (or GH_TOKEN) to raise the GitHub API rate limit.

usage() {
  cat <<'EOF'
Check the pinned runtime versions in every Dockerfile against upstream.

By default this script only reports; with --apply it also rewrites the
version and checksum ARGs in place.

Usage:
  ./scripts/check-updates.sh
  ./scripts/check-updates.sh --apply
  ./scripts/check-updates.sh --help

Exit status:
  0  all pinned versions are up to date (or the updates were applied)
  1  updates are available (check mode only)
  2  usage error
  3  one or more checks failed

Sources:
  chisel   -> latest stable release on GitHub (canonical/chisel)
  Bun      -> latest stable Bun <major> release on GitHub (oven-sh/bun)
  Node.js  -> latest release of the same major from nodejs.org/dist/index.json
  Java     -> latest Liberica release for the same feature version that ships
              a plain JRE tarball (bell-sw/Liberica); CRaC-only builds skipped

Set GITHUB_TOKEN (or GH_TOKEN) to raise the GitHub API rate limit.

Progress is written to stderr; the final summary table is written to stdout.
EOF
}

APPLY=false

case "${1:-}" in
  "") ;;
  --apply)
    APPLY=true
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    printf 'error: unknown argument %s (supported: --apply)\n' "${1}" >&2
    usage >&2
    exit 2
    ;;
esac

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

command -v curl >/dev/null 2>&1 || { printf 'error: curl is required\n' >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { printf 'error: python3 is required\n' >&2; exit 1; }

AUTH=()
if [[ -n "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]]; then
  AUTH=(-H "Authorization: Bearer ${GITHUB_TOKEN:-${GH_TOKEN:-}}")
fi

gh_api() {
  curl -fsSL --retry 3 --retry-delay 2 \
    -H "Accept: application/vnd.github+json" \
    -H "User-Agent: chiseled-runtimes-check-updates" \
    "${AUTH[@]}" \
    "https://api.github.com$1"
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# ---------------------------------------------------------------------------
# Progress helpers
#
# All progress/diagnostic output goes to stderr so that stdout only contains
# the final summary table (useful when piping or redirecting the report).
# ---------------------------------------------------------------------------

section() {
  printf '\n==> %s\n' "$*" >&2
}

step_begin() {
  printf '  %-58s ... ' "$*" >&2
}

step_done() {
  printf 'done\n' >&2
}

step_fail() {
  printf 'FAILED\n' >&2
}

# Run a command as a progress step. Its stderr is hidden on success and
# printed (indented) on failure so the failing step is obvious.
with_step() { # <label> <command...>
  local label="$1"
  shift
  local errfile="${TMP_DIR}/step.err"
  local status=0

  step_begin "${label}"
  if "$@" 2>"${errfile}"; then
    step_done
    return 0
  else
    status=$?
  fi

  step_fail
  printf 'error: %s (exit %d)\n' "${label}" "${status}" >&2
  if [[ -s "${errfile}" ]]; then
    sed 's/^/      /' "${errfile}" >&2
  fi
  return "${status}"
}

# Like with_step, but captures stdout into the named variable.
with_step_capture() { # <label> <var> <command...>
  local label="$1"
  local var="$2"
  shift 2
  local errfile="${TMP_DIR}/step.err"
  local status=0
  local output=""

  step_begin "${label}"
  if output="$("$@" 2>"${errfile}")"; then
    step_done
    printf -v "${var}" '%s' "${output}"
    return 0
  else
    status=$?
  fi

  step_fail
  printf 'error: %s (exit %d)\n' "${label}" "${status}" >&2
  if [[ -s "${errfile}" ]]; then
    sed 's/^/      /' "${errfile}" >&2
  fi
  return "${status}"
}

require_step() { # <label> <command...>
  with_step "$@" || {
    printf 'error: cannot continue without %s\n' "$1" >&2
    exit 3
  }
}

require_capture() { # <label> <var> <command...>
  with_step_capture "$@" || {
    printf 'error: cannot continue without %s\n' "$1" >&2
    exit 3
  }
}

# ---------------------------------------------------------------------------
# Upstream metadata
# ---------------------------------------------------------------------------

fetch_chisel_latest() {
  gh_api /repos/canonical/chisel/releases/latest |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["tag_name"])'
}

fetch_bun_releases() {
  gh_api "/repos/oven-sh/bun/releases?per_page=30" >"${TMP_DIR}/bun.json"
}

fetch_liberica_page() { # <page>
  gh_api "/repos/bell-sw/Liberica/releases?per_page=100&page=$1" \
    >"${TMP_DIR}/liberica-$1.json"
}

merge_liberica_releases() {
  python3 - "${TMP_DIR}/liberica-1.json" "${TMP_DIR}/liberica-2.json" >"${TMP_DIR}/liberica.json" <<'PY'
import json
import sys

releases = []
for path in sys.argv[1:]:
    try:
        releases.extend(json.load(open(path)))
    except (OSError, ValueError):
        pass
json.dump(releases, sys.stdout)
PY
}

fetch_node_index() {
  curl -fsSL --retry 3 --retry-delay 2 \
    "https://nodejs.org/dist/index.json" >"${TMP_DIR}/node-index.json"
}

node_latest() { # <major>
  python3 - "${TMP_DIR}/node-index.json" "$1" <<'PY'
import json
import sys

index = json.load(open(sys.argv[1]))
major = int(sys.argv[2])
for entry in index:
    version = entry["version"]
    if version.startswith(f"v{major}."):
        print(version[1:])
        break
PY
}

bun_latest() { # <major>
  python3 - "${TMP_DIR}/bun.json" "$1" <<'PY'
import json
import re
import sys

releases = json.load(open(sys.argv[1]))
major = sys.argv[2]
required = {"bun-linux-x64.zip", "bun-linux-aarch64.zip"}
for release in releases:
    if release.get("prerelease"):
        continue
    tag = release["tag_name"]
    match = re.match(r"bun-v(\d+)\.", tag)
    if not match or match.group(1) != major:
        continue
    if required <= {asset["name"] for asset in release.get("assets", [])}:
        print(tag)
        break
PY
}

liberica_latest() { # <feature version>
  python3 - "${TMP_DIR}/liberica.json" "$1" <<'PY'
import json
import re
import sys

releases = json.load(open(sys.argv[1]))
feature = sys.argv[2]
pattern = re.compile(rf"^{re.escape(feature)}(?:u|\.)")
for release in releases:
    if release.get("prerelease"):
        continue
    tag = release["tag_name"]
    if not pattern.match(tag):
        continue
    names = {asset["name"] for asset in release.get("assets", [])}
    # Skip CRaC-only builds (e.g. 17.0.21.1+6): they carry no plain JRE tarball.
    if (
        f"bellsoft-jre{tag}-linux-amd64.tar.gz" in names
        and f"bellsoft-jre{tag}-linux-aarch64.tar.gz" in names
    ):
        print(tag)
        break
PY
}

node_checksums() { # <version> -> "<amd64> <arm64>"
  local version="$1"
  local file="${TMP_DIR}/node-${version}-SHASUMS256.txt"
  curl -fsSL --retry 3 --retry-delay 2 \
    "https://nodejs.org/dist/v${version}/SHASUMS256.txt" >"${file}"
  python3 - "${file}" "${version}" <<'PY'
import sys

path, version = sys.argv[1:3]
wanted = {
    f"node-v{version}-linux-x64.tar.xz": "amd64",
    f"node-v{version}-linux-arm64.tar.xz": "arm64",
}
found = {}
for line in open(path):
    parts = line.split()
    if len(parts) == 2 and parts[1] in wanted:
        found[wanted[parts[1]]] = parts[0]
print(found.get("amd64", ""), found.get("arm64", ""))
PY
}

bun_checksums() { # <tag> -> "<amd64> <arm64>"
  local tag="$1"
  local file="${TMP_DIR}/${tag}-SHASUMS256.txt"
  curl -fsSL --retry 3 --retry-delay 2 \
    "https://github.com/oven-sh/bun/releases/download/${tag}/SHASUMS256.txt" >"${file}"
  python3 - "${file}" <<'PY'
import sys

wanted = {"bun-linux-x64.zip": "amd64", "bun-linux-aarch64.zip": "arm64"}
found = {}
for line in open(sys.argv[1]):
    parts = line.split()
    if len(parts) == 2 and parts[1] in wanted:
        found[wanted[parts[1]]] = parts[0]
print(found.get("amd64", ""), found.get("arm64", ""))
PY
}

liberica_checksums() { # <tag> -> "<amd64> <arm64>"
  local tag="$1"
  local checksums amd64 arm64

  checksums="$(python3 - "${TMP_DIR}/liberica.json" "${tag}" <<'PY'
import json
import sys

releases = json.load(open(sys.argv[1]))
tag = sys.argv[2]
assets = {}
for release in releases:
    if release.get("tag_name") == tag:
        assets = {asset["name"]: asset for asset in release.get("assets", [])}
        break

out = []
for arch in ("amd64", "aarch64"):
    asset = assets.get(f"bellsoft-jre{tag}-linux-{arch}.tar.gz") or {}
    digest = asset.get("digest") or ""
    out.append(digest[len("sha256:"):] if digest.startswith("sha256:") else "")
print(" ".join(out))
PY
)"

  amd64="${checksums%% *}"
  arm64="${checksums##* }"

  # Older releases may not expose a digest in the API; hash the tarball instead.
  if [[ -z "${amd64}" ]]; then
    amd64="$(curl -fsSL --retry 3 --retry-delay 2 \
      "https://github.com/bell-sw/Liberica/releases/download/${tag}/bellsoft-jre${tag}-linux-amd64.tar.gz" |
      sha256sum | cut -d' ' -f1)"
  fi
  if [[ -z "${arm64}" ]]; then
    arm64="$(curl -fsSL --retry 3 --retry-delay 2 \
      "https://github.com/bell-sw/Liberica/releases/download/${tag}/bellsoft-jre${tag}-linux-aarch64.tar.gz" |
      sha256sum | cut -d' ' -f1)"
  fi

  printf '%s %s\n' "${amd64}" "${arm64}"
}

# ---------------------------------------------------------------------------
# Dockerfile helpers
# ---------------------------------------------------------------------------

get_arg() { # <file> <name>
  awk -v name="$2" '
    index($0, "ARG " name "=") == 1 {
      sub("^ARG " name "=", "")
      print
      exit
    }
  ' "$1"
}

set_arg() { # <file> <name> <value>
  python3 - "$1" "$2" "$3" <<'PY'
import re
import sys

path, name, value = sys.argv[1:4]
with open(path) as handle:
    text = handle.read()

pattern = re.compile(rf"^ARG {re.escape(name)}=.*$", re.MULTILINE)
updated, count = pattern.subn(f"ARG {name}={value}", text)
if count != 1:
    sys.exit(f"error: expected exactly one ARG {name}= line in {path}, found {count}")

with open(path, "w") as handle:
    handle.write(updated)
PY
}

apply_component() { # <rel> <file> <comp> <latest> <tag>
  local rel="$1"
  local file="$2"
  local comp="$3"
  local latest="$4"
  local tag="$5"
  local checksums=""
  local amd64=""
  local arm64=""

  case "${comp}" in
    chisel)
      with_step "  set CHISEL_VERSION=${latest} in ${rel}" \
        set_arg "${file}" CHISEL_VERSION "${latest}" || return 1
      return 0
      ;;
    nodejs)
      with_step_capture "  fetch Node.js ${latest} checksums" checksums \
        node_checksums "${latest}" || return 1
      ;;
    bun)
      with_step_capture "  fetch Bun ${latest} checksums" checksums \
        bun_checksums "${tag}" || return 1
      ;;
    java)
      with_step_capture "  fetch Liberica ${latest} checksums" checksums \
        liberica_checksums "${latest}" || return 1
      ;;
    *)
      printf 'error: %s (%s): unsupported runtime\n' "${rel}" "${comp}" >&2
      return 1
      ;;
  esac

  read -r amd64 arm64 <<<"${checksums}"
  if [[ -z "${amd64}" || -z "${arm64}" ]]; then
    printf 'error: %s (%s): could not resolve checksums for %s\n' \
      "${rel}" "${comp}" "${latest}" >&2
    return 1
  fi

  case "${comp}" in
    nodejs)
      with_step "  set NODE_VERSION=${latest} in ${rel}" \
        set_arg "${file}" NODE_VERSION "${latest}" || return 1
      with_step "  set NODE_SHA256_AMD64 in ${rel}" \
        set_arg "${file}" NODE_SHA256_AMD64 "${amd64}" || return 1
      with_step "  set NODE_SHA256_ARM64 in ${rel}" \
        set_arg "${file}" NODE_SHA256_ARM64 "${arm64}" || return 1
      ;;
    bun)
      with_step "  set BUN_VERSION=${latest} in ${rel}" \
        set_arg "${file}" BUN_VERSION "${latest}" || return 1
      with_step "  set BUN_SHA256_AMD64 in ${rel}" \
        set_arg "${file}" BUN_SHA256_AMD64 "${amd64}" || return 1
      with_step "  set BUN_SHA256_ARM64 in ${rel}" \
        set_arg "${file}" BUN_SHA256_ARM64 "${arm64}" || return 1
      ;;
    java)
      with_step "  set LIBERICA_VERSION=${latest} in ${rel}" \
        set_arg "${file}" LIBERICA_VERSION "${latest}" || return 1
      with_step "  set LIBERICA_SHA256_AMD64 in ${rel}" \
        set_arg "${file}" LIBERICA_SHA256_AMD64 "${amd64}" || return 1
      with_step "  set LIBERICA_SHA256_ARM64 in ${rel}" \
        set_arg "${file}" LIBERICA_SHA256_ARM64 "${arm64}" || return 1
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Fetch upstream metadata
# ---------------------------------------------------------------------------

section "Fetching upstream metadata"

require_capture "chisel: latest GitHub release" CHISEL_LATEST fetch_chisel_latest
require_step "Bun: GitHub releases" fetch_bun_releases
require_step "Java: Liberica GitHub releases (page 1)" fetch_liberica_page 1
require_step "Java: Liberica GitHub releases (page 2)" fetch_liberica_page 2
require_step "Java: combine Liberica release pages" merge_liberica_releases
require_step "Node.js: release index" fetch_node_index

# ---------------------------------------------------------------------------
# Check Dockerfiles
# ---------------------------------------------------------------------------

mapfile -t dockerfiles < <(find . -name Dockerfile -not -path './.git/*' | sort)
total="${#dockerfiles[@]}"

section "Checking pinned versions in ${total} Dockerfile(s)"

result_status=()
result_file=()
result_comp=()
result_current=()
result_latest=()

record_result() { # <status> <file> <comp> <current> <latest>
  result_status+=("$1")
  result_file+=("$2")
  result_comp+=("$3")
  result_current+=("$4")
  result_latest+=("$5")
}

updates=0
applied=0
errors=0
skipped=0

for i in "${!dockerfiles[@]}"; do
  file="${dockerfiles[i]}"
  rel="${file#./}"
  label="[$(printf '%2d' "$((i + 1))")/${total}] ${rel}"

  comp=""
  cur=""
  latest=""
  tag=""

  if cur="$(get_arg "${file}" CHISEL_VERSION)" && [[ -n "${cur}" ]]; then
    comp="chisel"
  elif cur="$(get_arg "${file}" BUN_VERSION)" && [[ -n "${cur}" ]]; then
    comp="bun"
  elif cur="$(get_arg "${file}" NODE_VERSION)" && [[ -n "${cur}" ]]; then
    comp="nodejs"
  elif cur="$(get_arg "${file}" LIBERICA_VERSION)" && [[ -n "${cur}" ]]; then
    comp="java"
  else
    skipped=$((skipped + 1))
    printf '  %-58s ... skipped (no pinned runtime)\n' "${label}" >&2
    record_result "skip" "${rel}" "-" "-" "-"
    continue
  fi

  step_begin "${label} (${comp})"

  errfile="${TMP_DIR}/check.err"
  : >"${errfile}"
  status=0
  case "${comp}" in
    chisel)
      latest="${CHISEL_LATEST}"
      ;;
    bun)
      tag="$(bun_latest "${cur%%.*}" 2>"${errfile}")" || status=$?
      latest="${tag#bun-v}"
      ;;
    nodejs)
      latest="$(node_latest "${cur%%.*}" 2>"${errfile}")" || status=$?
      ;;
    java)
      latest="$(liberica_latest "${cur%%[!0-9]*}" 2>"${errfile}")" || status=$?
      ;;
  esac

  if ((status != 0)); then
    step_fail
    errors=$((errors + 1))
    printf 'error: %s (%s): could not resolve the latest version\n' \
      "${rel}" "${comp}" >&2
    if [[ -s "${errfile}" ]]; then
      sed 's/^/      /' "${errfile}" >&2
    fi
    record_result "error" "${rel}" "${comp}" "${cur}" "-"
    continue
  fi

  if [[ -z "${latest}" ]]; then
    step_fail
    errors=$((errors + 1))
    printf 'error: %s (%s): no upstream release found for current version %s\n' \
      "${rel}" "${comp}" "${cur}" >&2
    record_result "error" "${rel}" "${comp}" "${cur}" "-"
    continue
  fi

  if [[ "${latest}" == "${cur}" ]]; then
    printf 'ok (%s)\n' "${cur}" >&2
    record_result "ok" "${rel}" "${comp}" "${cur}" "${latest}"
    continue
  fi

  updates=$((updates + 1))
  printf 'update (%s -> %s)\n' "${cur}" "${latest}" >&2

  if [[ "${APPLY}" != true ]]; then
    record_result "update" "${rel}" "${comp}" "${cur}" "${latest}"
    continue
  fi

  if apply_component "${rel}" "${file}" "${comp}" "${latest}" "${tag}"; then
    applied=$((applied + 1))
    record_result "applied" "${rel}" "${comp}" "${cur}" "${latest}"
  else
    errors=$((errors + 1))
    printf 'error: %s (%s): failed to apply update %s -> %s\n' \
      "${rel}" "${comp}" "${cur}" "${latest}" >&2
    record_result "error" "${rel}" "${comp}" "${cur}" "${latest}"
  fi
done

# ---------------------------------------------------------------------------
# Summary table
# ---------------------------------------------------------------------------

printf '\n'
printf '%-8s %-44s %-9s %-16s %-16s\n' \
  "STATUS" "DOCKERFILE" "RUNTIME" "CURRENT" "LATEST"
printf '%s\n' "---------------------------------------------------------------------------------------------------"
for i in "${!result_status[@]}"; do
  printf '%-8s %-44s %-9s %-16s %-16s\n' \
    "${result_status[i]}" \
    "${result_file[i]}" \
    "${result_comp[i]}" \
    "${result_current[i]}" \
    "${result_latest[i]}"
done

printf '\n'

if ((errors > 0)); then
  if [[ "${APPLY}" == true ]]; then
    printf '%d update(s) applied, %d check(s) failed.\n' "${applied}" "${errors}" >&2
  else
    printf '%d check(s) failed.\n' "${errors}" >&2
  fi
  for i in "${!result_status[@]}"; do
    if [[ "${result_status[i]}" == "error" ]]; then
      printf '  - %s (%s)\n' "${result_file[i]}" "${result_comp[i]}" >&2
    fi
  done
  exit 3
fi

if ((updates == 0)); then
  printf 'All pinned versions are up to date.\n'
  if ((skipped > 0)); then
    printf '(%d Dockerfile(s) skipped because they have no pinned runtime.)\n' "${skipped}"
  fi
  exit 0
fi

if [[ "${APPLY}" == true ]]; then
  printf '%d update(s) applied.\n' "${updates}"
  exit 0
fi

printf '%d update(s) available.\n' "${updates}"
exit 1
