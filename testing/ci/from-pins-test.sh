#!/usr/bin/env bash
set -euo pipefail

if [ "${1:-}" = "--help" ]; then
  cat <<'HELP'
Usage: from-pins-test.sh [--help]

A FROM by tag alone builds whatever the tag points at on the day of the build, so a moved upstream tag would change the
image with no change here (R-189). Every FROM instruction of every Dockerfile in the repository (any case, any leading
space, an optional --platform=...) names an image pinned by digest (name:tag@sha256:<64 lowercase hex>) or an earlier
stage of the same Dockerfile, with at most AS <name> after it; any other FROM line fails, none is skipped. A ${NAME} or
$NAME in the image is first replaced by the default of a global ARG (an ARG NAME=value before the first FROM); an
unknown or empty ARG fails. A shell copy of merge-gate's testing/integration/ci/frompins_test.go, with its cases.
HELP
  exit 0
fi

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "${here}/${FROM_PINS_ROOT:-../..}" && pwd)"
want_files="${FROM_PINS_FILES:-1}"

pass=0
fail=0
it() {
  local name="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    pass=$((pass + 1))
    echo "ok   ${name}"
  else
    fail=$((fail + 1))
    echo "FAIL ${name}"
  fi
}

# expand_args IMAGE ARGS: IMAGE with each ${NAME} or $NAME replaced by its default in ARGS (lines NAME=value); prints
# nothing when a name has no default.
expand_args() {
  local image="$1" args="$2" name value
  local ref_re='\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?'
  while [[ "${image}" =~ ${ref_re} ]]; do
    name="${BASH_REMATCH[1]}"
    value="$(sed -n "s/^${name}=//p" <<<"${args}" | tail -n 1)"
    [ -n "${value}" ] || return 0
    image="${image//"\${${name}}"/${value}}"
    image="${image//"\$${name}"/${value}}"
  done
  printf '%s' "${image}"
}

# from_line LINE STAGES [ARGS]: prints "no" when LINE is not a FROM instruction, else "pinned" or "unpinned". STAGES is a
# space-separated list of lowercase stage names defined earlier; ARGS the global ARG defaults, one NAME=value a line.
from_line() {
  local line="$1" stages=" $2 " args="${3:-}" words first image
  read -r -a words <<<"${line}"
  first="${words[0]:-}"
  if [ "${first,,}" != from ]; then
    echo no
    return
  fi
  words=("${words[@]:1}")
  if [ "${#words[@]}" -gt 0 ] && [[ "${words[0],,}" == --platform=* ]]; then
    words=("${words[@]:1}")
  fi
  if [ "${#words[@]}" -eq 1 ] || { [ "${#words[@]}" -eq 3 ] && [ "${words[1],,}" = as ]; }; then
    image="$(expand_args "${words[0]}" "${args}")"
  else
    echo unpinned
    return
  fi
  if [[ "${image}" =~ ^[^@[:space:]]+:[^@[:space:]]+@sha256:[0-9a-f]{64}$ ]] || [[ "${stages}" == *" ${image,,} "* ]]; then
    echo pinned
  else
    echo unpinned
  fi
}

# from_stage LINE: the lowercase stage name a FROM instruction gives, empty when it gives none.
from_stage() {
  local words
  read -r -a words <<<"$1"
  local n="${#words[@]}"
  if [ "${n}" -ge 3 ] && [ "${words[0],,}" = from ] && [ "${words[n-2],,}" = as ]; then
    echo "${words[n-1],,}"
  fi
}

pin="sha256:$(printf 'e%.0s' $(seq 64))"
upper="sha256:$(printf 'E%.0s' $(seq 64))"
cases=(
  "pinned|FROM golang:1.27-alpine@${pin}"
  "pinned|from golang:1.27-alpine@${pin}"
  "pinned|FROM golang:1.27-alpine@${pin} AS build"
  "pinned|FROM --platform=linux/amd64 golang:1.27-alpine@${pin} AS build"
  "pinned|From --platform=\$BUILDPLATFORM alpine:3.22@${pin}"
  "pinned|  FROM alpine:3.22@${pin}"
  "pinned|FROM build"
  "pinned|from BUILD"
  "unpinned|from x"
  "unpinned|FROM --platform=linux/amd64 x:tag"
  "unpinned|FROM alpine:3.22"
  "unpinned|  from alpine:3.22"
  "unpinned|FROM x@${pin}"
  "unpinned|FROM alpine:3.22@sha256:abc"
  "unpinned|FROM alpine:3.22@${upper}"
  "unpinned|FROM alpine:3.22@${pin} AS"
  "unpinned|FROM alpine:3.22@${pin} extra words here"
  "unpinned|FROM"
  "unpinned|FROM --platform=linux/amd64"
)
for row in "${cases[@]}"; do
  want="${row%%|*}"
  line="${row#*|}"
  it "when the line is '${line}', it should say ${want}" test "$(from_line "${line}" build)" = "${want}"
done
args="VERSION=2.2.1
DIGEST=${pin}"
# The images are literal Dockerfile text, so ${...} stays unexpanded.
# shellcheck disable=SC2016
arg_cases=(
  'pinned|FROM vault:${VERSION}@${DIGEST}'
  'pinned|FROM vault:$VERSION@$DIGEST'
  'unpinned|FROM vault:${VERSION}'
  'unpinned|FROM vault:${NOPE}@${DIGEST}'
  'unpinned|FROM vault:${VERSION}@${VERSION}'
)
for row in "${arg_cases[@]}"; do
  want="${row%%|*}"
  line="${row#*|}"
  it "when the line is '${line}' with global ARGs VERSION and DIGEST, it should say ${want}" test "$(from_line "${line}" build "${args}")" = "${want}"
done
for line in "RUN from x" "# FROM alpine:3.22" "ARG FROM=x" ""; do
  it "when the line is '${line}', it should not be read as a FROM instruction" test "$(from_line "${line}" build)" = no
done

mapfile -t files < <(find "${root}" -path "${root}/.git" -prune -o -type f -name 'Dockerfile*' -print | sort)
it "when the Dockerfiles are listed, it should find ${want_files}" test "${#files[@]}" -eq "${want_files}"
for f in "${files[@]}"; do
  stages=""
  n=0
  global_args="$(awk '/^[[:space:]]*[Ff][Rr][Oo][Mm][[:space:]]/ { exit } /^[[:space:]]*ARG[[:space:]]+[A-Za-z_][A-Za-z0-9_]*=/ { sub(/^[[:space:]]*ARG[[:space:]]+/, ""); print }' "${f}")"
  while IFS= read -r line || [ -n "${line}" ]; do
    n=$((n + 1))
    got="$(from_line "${line}" "${stages}" "${global_args}")"
    [ "${got}" = no ] && continue
    it "when ${f#"${root}"/} line ${n} is '${line}', it should pin the image by digest" test "${got}" = pinned
    s="$(from_stage "${line}")"
    [ -n "${s}" ] && stages="${stages} ${s}"
  done <"${f}"
done

echo "${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
