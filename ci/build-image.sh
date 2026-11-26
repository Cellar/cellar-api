#!/bin/sh
set -eu

usage() {
  cat <<USAGE
Usage: build-image.sh [--help] NAME DOCKERFILE

Builds CONTEXT (default the repository root) as the context of DOCKERFILE with rootless BuildKit
(buildctl-daemonless.sh: no docker, no privileges) and pushes the candidate
\$CI_REGISTRY_IMAGE/NAME:ci-\$CI_PIPELINE_IID, importing the layer cache of main at
\$CI_REGISTRY_IMAGE/NAME:ci-cache-main and exporting it there from a pipeline of the
default branch only; any other pipeline exports to
ci-cache-branch-\$CI_COMMIT_REF_SLUG, which main never imports (a branch can push
any unprotected ci- tag, and a crafted cache that main imported would be built
into the image with an honest digest). Nothing is published under a
version tag here: ci/promote-image.sh copies the candidate, by the digest this
script records, to the version tag on protected main. A copy of console's
ci/build-image.sh, which copies merge-gate's.

NAME is the image's path under \$CI_REGISTRY_IMAGE (lowercase letters, digits and
inner dashes), or . for the project's root repository (\$CI_REGISTRY_IMAGE itself,
whose digest is recorded as DIGEST_IMAGE).

CONTEXT, when set, is a relative directory of letters, digits and . _ / -
with no .. segment; anything else fails before the build.

BUILD_ARGS, when set, is a space-separated list of NAME=VALUE build arguments
(NAME in capitals, VALUE of letters, digits and . _ : / + -); anything else
fails before the build.

Needs CI_REGISTRY, CI_REGISTRY_IMAGE, CI_JOB_TOKEN, CI_PIPELINE_IID,
CI_DEFAULT_BRANCH and CI_COMMIT_REF_SLUG, and CI_COMMIT_BRANCH on a branch
pipeline (set in GitLab CI). The registry login is written to ~/.docker/config.json from the job
token. POSIX sh, because the moby/buildkit:rootless job image has no bash.
USAGE
}

case "${1:-}" in
  --help|-h) usage; exit 0 ;;
esac

if [ $# -ne 2 ]; then
  usage >&2
  exit 2
fi

name="$1"
dockerfile="$2"
: "${CI_REGISTRY:?}" "${CI_REGISTRY_IMAGE:?}" "${CI_JOB_TOKEN:?}" "${CI_PIPELINE_IID:?}"
if [ -z "${CI_DEFAULT_BRANCH:-}" ] || [ -z "${CI_COMMIT_REF_SLUG:-}" ]; then
  echo "build-image: CI_DEFAULT_BRANCH and CI_COMMIT_REF_SLUG must be set: they decide which layer cache this pipeline may write" >&2
  exit 2
fi

case "${BUILD_ARGS:-}" in
  *[!A-Za-z0-9._:/+=\ -]*) echo "build-image: BUILD_ARGS holds a character outside NAME=VALUE" >&2; exit 2 ;;
esac
context="${CONTEXT-.}"
if ! printf '%s' "${context}" | grep -Eqx '[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*' ||
  printf '%s' "${context}" | grep -Eq '(^|/)\.\.(/|$)'; then
  echo "build-image: CONTEXT '${context}' is not a relative directory inside the repository" >&2
  exit 2
fi

set --
for arg in ${BUILD_ARGS:-}; do
  if ! printf '%s' "${arg}" | grep -Eqx '[A-Z][A-Z0-9_]*=[A-Za-z0-9._:/+-]*'; then
    echo "build-image: BUILD_ARGS entry '${arg}' is not NAME=VALUE" >&2
    exit 2
  fi
  set -- "$@" --opt "build-arg:${arg}"
done

if [ "${name}" = "." ]; then
  repo="${CI_REGISTRY_IMAGE}"
  digest_var="DIGEST_IMAGE"
elif printf '%s' "${name}" | grep -Eqx '[a-z0-9]([a-z0-9-]*[a-z0-9])?'; then
  repo="${CI_REGISTRY_IMAGE}/${name}"
  digest_var="DIGEST_$(printf '%s' "${name}" | tr 'a-z-' 'A-Z_')"
else
  echo "build-image: NAME '${name}' is not . or a lowercase image name" >&2
  exit 2
fi

candidate="${repo}:ci-${CI_PIPELINE_IID}"
cache="${repo}:ci-cache-main"
if [ "${CI_COMMIT_BRANCH:-}" = "${CI_DEFAULT_BRANCH}" ]; then
  export_cache="${cache}"
else
  export_cache="${repo}:ci-cache-branch-${CI_COMMIT_REF_SLUG}"
fi

XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/run}"
export XDG_RUNTIME_DIR
mkdir -p "${XDG_RUNTIME_DIR}" "${HOME}/.docker"
printf '{"auths":{"%s":{"auth":"%s"}}}' "${CI_REGISTRY}" \
  "$(printf 'gitlab-ci-token:%s' "${CI_JOB_TOKEN}" | base64 | tr -d '\n')" > "${HOME}/.docker/config.json"

echo "build-image: ${name}: pushing candidate ${candidate}"
metadata="$(mktemp)"
trap 'rm -f "${metadata}"' EXIT
buildctl-daemonless.sh build --progress plain --frontend dockerfile.v0 \
  --local "context=${context}" --local "dockerfile=$(dirname "${dockerfile}")" \
  --opt "filename=$(basename "${dockerfile}")" "$@" \
  --import-cache "type=registry,ref=${cache}" \
  --export-cache "type=registry,ref=${export_cache},mode=max,image-manifest=true,oci-mediatypes=true" \
  --output "type=image,name=${candidate},push=true" \
  --metadata-file "${metadata}"

# The digest of what was just pushed. The tag ci-<pipeline> can be overwritten by any
# pipeline of the project (CI_JOB_TOKEN can push), so whatever is published later must
# be named by this digest and not by the tag. DIGEST_ENV_FILE, when set, receives it as a
# dotenv line DIGEST_<NAME>=sha256:..., which a later job of this pipeline gets as a variable.
if [ -n "${DIGEST_ENV_FILE:-}" ]; then
  digest="$(tr -d '\n' < "${metadata}" | sed -n 's/.*"containerimage.digest" *: *"\(sha256:[0-9a-f]\{64\}\)".*/\1/p')"
  [ -n "${digest}" ] || { echo "build-image: ${name}: the build metadata holds no image digest" >&2; exit 1; }
  echo "${digest_var}=${digest}" >> "${DIGEST_ENV_FILE}"
  echo "build-image: ${name}: pushed ${candidate}@${digest}"
fi
