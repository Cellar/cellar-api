#!/usr/bin/env bash
# The strings checked are CI text, so ${...} and $VAR stay literal.
# shellcheck disable=SC2016
set -euo pipefail

if [ "${1:-}" = "--help" ]; then
  cat <<'HELP'
Usage: ci-build-test.sh [--help]

Checks the build and publishing wiring of .gitlab-ci.yml: every job runs on the wasp-ci runner (tags set once, in
default; no docker-in-docker), every job and service image is pinned by digest (a walk proved on planted tag-only
images), build-image builds the candidate with rootless BuildKit and records its digest, and only protected main
publishes: promote copies that digest to the version and latest tags, publish-binary uploads the package, pages and
release run there too. Needs yq (v4).
HELP
  exit 0
fi

here="$(cd "$(dirname "$0")" && pwd)"
ci="${here}/../../.gitlab-ci.yml"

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

field() { yq -r "$1" "${ci}" 2>/dev/null || echo "yq-error: $1"; }
script_of() { field ".[\"$1\"].script[]"; }
has() { grep -qF -- "$2" <<<"$1"; }
matches() { grep -Eq -- "$2" <<<"$1"; }
empty() { [ -z "$1" ]; }

main_only='$CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH && $CI_COMMIT_REF_PROTECTED == "true"'

it "when a job sets no tags, it should run on the wasp-ci runner" test "$(field '.default.tags | join(",")')" = wasp-ci
it "when a job would pick its own runner, it should not: tags are set only in default" test "$(grep -cE '^[[:space:]]*tags:' "${ci}")" -eq 1
it "when a job runs, it should never start docker-in-docker" bash -c "! grep -q dind '${ci}'"
it "when a job runs, it should never use a docker image" empty "$(grep -E '^[[:space:]]*(image|name):[[:space:]]*"?docker:' "${ci}")"

it "when the BuildKit image is named, it should be the rootless one pinned by digest" matches "$(field '.variables.BUILDKIT_IMAGE')" '^moby/buildkit:v[0-9.]+-rootless@sha256:[0-9a-f]{64}$'
it "when the skopeo image is named, it should be pinned by digest (promote runs it with the job token)" matches "$(field '.variables.SKOPEO_IMAGE')" '^quay\.io/skopeo/stable:v[0-9.]+@sha256:[0-9a-f]{64}$'

build="$(script_of build-image)"
it "when build-image builds, it should use the BuildKit image" test "$(field '.["build-image"].image.name')" = '$BUILDKIT_IMAGE'
it "when build-image builds, it should run BuildKit without a process sandbox" test "$(field '.["build-image"].variables.BUILDKITD_FLAGS')" = --oci-worker-no-process-sandbox
it "when build-image builds, it should build the root repository's image from the Dockerfile" has "${build}" 'ci/build-image.sh . Dockerfile'
it "when build-image builds, it should pass the app version as a build argument" test "$(field '.["build-image"].variables.BUILD_ARGS')" = 'APP_VERSION=$APP_VERSION'
it "when build-image builds, it should record the digest it pushed" test "$(field '.["build-image"].variables.DIGEST_ENV_FILE')" = digest.env
it "when build-image builds, it should hand the digest on as a dotenv report" test "$(field '.["build-image"].artifacts.reports.dotenv')" = digest.env
it "when build-image is in a branch pipeline, it should still build (the branch proves its image)" test "$(field '.["build-image"] | has("rules")')" = false

promote="$(script_of publish-docker)"
it "when publish-docker publishes, it should only run on protected main" test "$(field '.["publish-docker"].rules[0].if')" = "${main_only}"
it "when publish-docker publishes, it should need build-image's digest" test "$(field '.["publish-docker"].needs[] | select(.job == "build-image") | .artifacts')" = true
it "when publish-docker publishes, it should copy the recorded digest to the version and latest" has "${promote}" 'ci/promote-image.sh "$CI_REGISTRY_IMAGE" "$DIGEST_IMAGE" "$APP_VERSION" latest'

for job in publish-binary pages release; do
  it "when ${job} publishes, it should only run on protected main" test "$(field ".[\"${job}\"].rules[0].if")" = "${main_only}"
  it "when ${job} publishes, it should have no other rule" test "$(field ".[\"${job}\"].rules | length")" = 1
done

# On the Kubernetes executor the services share the job pod's network, so each listens on a port of its own: valkey on
# 6380 (redis keeps 6379), and the tests reach it there.
it "when the tests start valkey beside redis, it should listen on 6380" test "$(field '.[".api-test-depends"].services[] | select(.alias == "valkey") | .command | join(" ")')" = "valkey-server --port 6380"
it "when the tests reach valkey, they should use port 6380" test "$(field '.[".api-test-depends"].variables.DATASTORE_VALKEY_PORT')" = 6380

# Every image a job or its services run in (default.image and each job's image or image.name, services by name, hidden
# templates included) is pinned: a digest reference itself, or a $VAR or ${VAR} whose top-level variable is one.
image_pinned() {
  local image="$1" ref
  if [[ "${image}" =~ ^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?$ ]]; then
    ref="$(field ".variables.${BASH_REMATCH[1]}")"
    [[ "${ref}" =~ ^[^@[:space:]]+:[^@[:space:]]+@sha256:[0-9a-f]{64}$ ]]
  else
    [[ "${image}" =~ ^[^@[:space:]]+:[^@[:space:]]+@sha256:[0-9a-f]{64}$ ]]
  fi
}
not_pinned() { ! image_pinned "$1"; }
pin="sha256:$(printf 'e%.0s' $(seq 64))"
it "when an image is a digest reference, it should be pinned" image_pinned "golang:1.25-bookworm@${pin}"
it "when an image is a tag alone, it should not be pinned" not_pinned golang:1.25-bookworm
it "when an image is a variable that is not defined, it should not be pinned" not_pinned '$NO_SUCH_IMAGE'

# job_images FILE: "job image" lines for every top-level mapping of FILE with an image, and "job/service image" lines for
# its services.
job_images() {
  local ci="$1"
  field 'to_entries | .[] | select(.value | tag == "!!map") | select(.value | has("image")) | .key + " " + (.value.image.name // .value.image)'
  field 'to_entries | .[] | select(.value | tag == "!!map") | select(.value | has("services")) | .key as $k | .value.services[] | $k + "/service " + (.name // .)'
}

unpinned_jobs() {
  local ci="$1" job image
  while read -r job image; do
    [ -n "${job}" ] || continue
    image_pinned "${image}" || echo "${job}"
  done <<<"$(job_images "$1")"
}

walked_images="$(job_images "${ci}")"
it "when the jobs with an image are listed, it should find them" test -n "${walked_images}"
while read -r job image; do
  [ -n "${job}" ] || continue
  it "when ${job} runs in ${image}, it should be pinned by digest" image_pinned "${image}"
done <<<"${walked_images}"

planted="$(mktemp)"
cp "${ci}" "${planted}"
cat >>"${planted}" <<'PLANTED'

planted-tag-only-job:
  image: alpine:3.22
  script: [true]

.planted-tag-only-template:
  image:
    name: busybox:1.37
  services:
    - name: redis:8-alpine
PLANTED
it "when a planted job, hidden template and service run in tag-only images, the walk should report exactly those three" \
  test "$(unpinned_jobs "${planted}" | sort | paste -sd' ')" = ".planted-tag-only-template .planted-tag-only-template/service planted-tag-only-job"
rm -f "${planted}"

echo "${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
