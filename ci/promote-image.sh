#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<USAGE
Usage: promote-image.sh [--help] IMAGE DIGEST VERSION [EXTRA_TAG...]

Copies IMAGE@DIGEST, the candidate this pipeline's build-image pushed and recorded
(DIGEST_<NAME>), to IMAGE:VERSION and IMAGE:EXTRA_TAG for each extra tag, inside
the registry (skopeo copy --preserve-digests: nothing is rebuilt or repacked). It
copies by digest and never by the candidate tag ci-<pipeline>, which any pipeline
of the project can overwrite.

Version tags are immutable: if IMAGE:VERSION already exists, nothing is copied
and the script says to bump the version (the manifest pins the version tag with
imagePullPolicy IfNotPresent). Only a registry answer that the tag is missing
("manifest unknown", "no such manifest", "not found") leads to a copy; any other
inspect error fails the job. DIGEST must be sha256:<64 lowercase hex>.

skopeo reads the registry login from SKOPEO_CREDS (user:password) when set.
USAGE
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

if [[ $# -lt 3 ]]; then
  usage >&2
  exit 2
fi

image="$1"
digest="$2"
version="$3"
shift 3

if [[ ! "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "promote-image: '${digest}' is not a sha256 digest; build-image records one as DIGEST_<NAME>" >&2
  exit 2
fi

creds=()
inspect_creds=()
if [[ -n "${SKOPEO_CREDS:-}" ]]; then
  creds=(--src-creds "${SKOPEO_CREDS}" --dest-creds "${SKOPEO_CREDS}")
  inspect_creds=(--creds "${SKOPEO_CREDS}")
fi

inspect_rc=0
inspect_err="$(skopeo inspect --raw "${inspect_creds[@]}" "docker://${image}:${version}" 2>&1 >/dev/null)" || inspect_rc=$?
if [[ "${inspect_rc}" -eq 0 ]]; then
  echo "promote-image: ${image}:${version} already exists; not overwriting it." >&2
  echo "promote-image: bump the image's version to ship a change." >&2
  exit 0
fi
shopt -s nocasematch
if [[ ! "${inspect_err}" =~ (manifest\ unknown|no\ such\ manifest|not\ found) || "${inspect_err}" =~ no\ such\ host ]]; then
  echo "promote-image: can't tell whether ${image}:${version} exists (skopeo inspect exit ${inspect_rc}):" >&2
  echo "promote-image: ${inspect_err:-no error output}" >&2
  exit 1
fi
shopt -u nocasematch

for tag in "${version}" "$@"; do
  skopeo copy --preserve-digests "${creds[@]}" "docker://${image}@${digest}" "docker://${image}:${tag}"
done
echo "promote-image: ${image}@${digest} is now ${image}:${version}${*:+ $*}"
