#!/usr/bin/env bash
set -euo pipefail

if [ "${1:-}" = "--help" ]; then
  cat <<'HELP'
Usage: build-image-test.sh [--help]

Tests ci/build-image.sh against a fake buildctl-daemonless.sh on PATH: the candidate tag, the layer cache
(every pipeline imports only ci-cache-main, which only a default-branch pipeline exports; any other exports to
ci-cache-branch-<slug>), the registry login from the job token, the digest it records, and its exit status.
HELP
  exit 0
fi

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "${here}/../.." && pwd)"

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

sandbox="$(mktemp -d)"
trap 'rm -rf "${sandbox}"' EXIT
mkdir -p "${sandbox}/bin" "${sandbox}/home"
cat > "${sandbox}/bin/buildctl-daemonless.sh" <<'FAKE'
#!/bin/sh
echo "$*" >> "${FAKE_LOG}"
while [ $# -gt 0 ]; do
  if [ "$1" = "--metadata-file" ]; then
    printf '%s' "${FAKE_METADATA:-{\"containerimage.digest\":\"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}" > "$2"
  fi
  shift
done
exit "${FAKE_RC:-0}"
FAKE
chmod +x "${sandbox}/bin/buildctl-daemonless.sh"

log="${sandbox}/log"
digests="${sandbox}/digests"

# run_build RC [VAR=value ...]: runs the script for the image server with the given overrides; UNSET names one variable to leave out.
run_build() {
  local fake_rc="$1"
  shift
  local vars=() kv
  for kv in DIGEST_ENV_FILE="${digests}" CI_REGISTRY=registry.example CI_REGISTRY_IMAGE=registry.example/g/p CI_JOB_TOKEN=tok \
    CI_PIPELINE_IID=42 CI_DEFAULT_BRANCH=main CI_COMMIT_BRANCH=main CI_COMMIT_REF_SLUG=main "$@"; do
    [ "${kv%%=*}" = "${UNSET:-}" ] || vars+=("${kv}")
  done
  : > "${log}"
  : > "${digests}"
  rc=0
  env -i PATH="${sandbox}/bin:${PATH}" HOME="${sandbox}/home" XDG_RUNTIME_DIR="${sandbox}/run" FAKE_LOG="${log}" FAKE_RC="${fake_rc}" \
    "${vars[@]}" sh "${root}/ci/build-image.sh" server Dockerfile >/dev/null 2>&1 || rc=$?
}

refs_of() { grep -oE -- "--$1 type=registry,ref=[^ ,]+" "${log}" | sort -u | sed 's/.*ref=//'; }

echo "when the image builds on main"
run_build 0
it "it should exit 0" test "${rc}" -eq 0
it "it should push the candidate ci-<pipeline>" grep -qF 'type=image,name=registry.example/g/p/server:ci-42,push=true' "${log}"
it "it should import only the cache of main" test "$(refs_of import-cache)" = registry.example/g/p/server:ci-cache-main
it "it should export the cache of main" test "$(refs_of export-cache)" = registry.example/g/p/server:ci-cache-main
it "it should build the Dockerfile with the repository root as context" grep -qF -- '--local context=. --local dockerfile=. --opt filename=Dockerfile' "${log}"
it "it should log in to the registry with the job token" grep -qF "$(printf 'gitlab-ci-token:tok' | base64)" "${sandbox}/home/.docker/config.json"
it "it should record the pushed digest as DIGEST_SERVER" grep -qx 'DIGEST_SERVER=sha256:a\{64\}' "${digests}"

for branch in "feature/x:feature-x" "Main:main" "main-2:main-2"; do
  echo "when a branch pipeline of '${branch%%:*}' builds"
  run_build 0 CI_COMMIT_BRANCH="${branch%%:*}" CI_COMMIT_REF_SLUG="${branch##*:}"
  it "it should exit 0" test "${rc}" -eq 0
  it "it should export the cache to its own branch tag only" test "$(refs_of export-cache)" = "registry.example/g/p/server:ci-cache-branch-${branch##*:}"
  it "it should import only the cache of main" test "$(refs_of import-cache)" = registry.example/g/p/server:ci-cache-main
done

echo "when a pipeline has no branch (a tag pipeline)"
UNSET=CI_COMMIT_BRANCH run_build 0 CI_COMMIT_REF_SLUG=v1
it "it should exit 0" test "${rc}" -eq 0
it "it should never export to the cache of main" test "$(refs_of export-cache)" = registry.example/g/p/server:ci-cache-branch-v1

for missing in CI_COMMIT_REF_SLUG CI_DEFAULT_BRANCH CI_JOB_TOKEN; do
  echo "when ${missing} is unset"
  UNSET="${missing}" run_build 0
  it "it should fail" test "${rc}" -ne 0
  it "it should not build" test ! -s "${log}"
done

echo "when the build fails"
run_build 3
it "it should fail" test "${rc}" -ne 0
it "it should record no digest" test ! -s "${digests}"

echo "when the build metadata holds no digest"
run_build 0 FAKE_METADATA='{}'
it "it should fail" test "${rc}" -ne 0
it "it should record no digest" test ! -s "${digests}"

echo "when a context directory is given"
run_build 0 CONTEXT=img
it "it should exit 0" test "${rc}" -eq 0
it "it should build with that directory as context" grep -qF -- '--local context=img ' "${log}"

for bad in "/etc" "../x" "img/../.." "a b" "img;id" ""; do
  echo "when the context is '${bad}'"
  run_build 0 CONTEXT="${bad}"
  it "it should exit 2" test "${rc}" -eq 2
  it "it should not build" test ! -s "${log}"
done

echo "when build arguments are given"
run_build 0 BUILD_ARGS="TSHOCK_VERSION=1.6.3 OTHER=x"
it "it should exit 0" test "${rc}" -eq 0
it "it should pass TSHOCK_VERSION to the Dockerfile" grep -qF -- '--opt build-arg:TSHOCK_VERSION=1.6.3' "${log}"
it "it should pass each argument" grep -qF -- '--opt build-arg:OTHER=x' "${log}"

for bad in "vault_version=1" "VAULT VERSION" "=1" "A=\$(id)" "A=b;c"; do
  echo "when a build argument is '${bad}'"
  run_build 0 BUILD_ARGS="${bad}"
  it "it should exit 2" test "${rc}" -eq 2
  it "it should not build" test ! -s "${log}"
done

echo "when the image is the project's root repository (NAME .)"
run_build_named() {
  local name="$1"
  shift
  : > "${log}"
  : > "${digests}"
  rc=0
  env -i PATH="${sandbox}/bin:${PATH}" HOME="${sandbox}/home" XDG_RUNTIME_DIR="${sandbox}/run" FAKE_LOG="${log}" FAKE_RC=0 \
    DIGEST_ENV_FILE="${digests}" CI_REGISTRY=registry.example CI_REGISTRY_IMAGE=registry.example/g/p CI_JOB_TOKEN=tok \
    CI_PIPELINE_IID=42 CI_DEFAULT_BRANCH=main CI_COMMIT_BRANCH=main CI_COMMIT_REF_SLUG=main "$@" \
    sh "${root}/ci/build-image.sh" "${name}" Dockerfile >/dev/null 2>&1 || rc=$?
}
run_build_named .
it "it should exit 0" test "${rc}" -eq 0
it "it should push the candidate at the root repository" grep -qF 'type=image,name=registry.example/g/p:ci-42,push=true' "${log}"
it "it should import and export the root repository's cache of main" test "$(refs_of export-cache)" = registry.example/g/p:ci-cache-main
it "it should record the digest as DIGEST_IMAGE" grep -qx 'DIGEST_IMAGE=sha256:a\{64\}' "${digests}"

for bad in "" ".." "a/b" "A" "-x" "a b"; do
  echo "when the name is '${bad}'"
  run_build_named "${bad}"
  it "it should exit 2" test "${rc}" -eq 2
  it "it should not build" test ! -s "${log}"
done

echo "${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
