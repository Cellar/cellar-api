#!/usr/bin/env bash
set -euo pipefail

if [ "${1:-}" = "--help" ]; then
  cat <<'HELP'
Usage: promote-image-test.sh [--help]

Tests ci/promote-image.sh against a fake skopeo on PATH: it copies the candidate by its digest (never by a tag)
to the version tag and the extra tags with the digest preserved, leaves an existing version tag alone, and fails
on a digest that is not one or on a registry error it cannot read as "missing".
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
mkdir -p "${sandbox}/bin"
cat > "${sandbox}/bin/skopeo" <<'FAKE'
#!/bin/sh
echo "$*" >> "${FAKE_LOG}"
if [ "$1" = inspect ]; then
  [ -n "${FAKE_INSPECT_ERR:-}" ] && { echo "${FAKE_INSPECT_ERR}" >&2; exit 1; }
  exit 0
fi
exit "${FAKE_COPY_RC:-0}"
FAKE
chmod +x "${sandbox}/bin/skopeo"

log="${sandbox}/log"
digest="sha256:$(printf 'b%.0s' $(seq 64))"

# run_promote DIGEST [VAR=value ...]
run_promote() {
  local d="$1"
  shift
  : > "${log}"
  rc=0
  env PATH="${sandbox}/bin:${PATH}" FAKE_LOG="${log}" FAKE_INSPECT_ERR="manifest unknown" SKOPEO_CREDS=u:p "$@" \
    bash "${root}/ci/promote-image.sh" registry.example/g/p/ctl "${d}" 0.1.1 abc1234 >/dev/null 2>&1 || rc=$?
}

copies() { grep '^copy ' "${log}" || true; }

echo "when the version tag is new"
run_promote "${digest}"
it "it should exit 0" test "${rc}" -eq 0
it "it should copy the candidate by its digest to the version tag" grep -qF "copy --preserve-digests --src-creds u:p --dest-creds u:p docker://registry.example/g/p/ctl@${digest} docker://registry.example/g/p/ctl:0.1.1" "${log}"
it "it should copy the same digest to each extra tag" grep -qF "copy --preserve-digests --src-creds u:p --dest-creds u:p docker://registry.example/g/p/ctl@${digest} docker://registry.example/g/p/ctl:abc1234" "${log}"
it "it should never copy from a tag" test -z "$(copies | grep -E 'docker://[^ @]+:[^ ]+ docker://' || true)"

echo "when the version tag already exists"
run_promote "${digest}" FAKE_INSPECT_ERR=
it "it should exit 0" test "${rc}" -eq 0
it "it should copy nothing" test -z "$(copies)"

echo "when the registry answers with an error that is not 'missing'"
run_promote "${digest}" FAKE_INSPECT_ERR="unauthorized: authentication required"
it "it should fail" test "${rc}" -ne 0
it "it should copy nothing" test -z "$(copies)"

for bad in "" "ci-42" "sha256:abc" "sha256:$(printf 'B%.0s' $(seq 64))" "${digest} x"; do
  echo "when the digest is '${bad}'"
  run_promote "${bad}"
  it "it should exit 2" test "${rc}" -eq 2
  it "it should not call skopeo" test ! -s "${log}"
done

echo "when the copy fails"
run_promote "${digest}" FAKE_COPY_RC=1
it "it should fail" test "${rc}" -ne 0

echo "${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
