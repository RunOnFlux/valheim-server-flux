#!/bin/bash
# Which upstream release does this build use, and does the scheduled run have anything to publish?
#
#   .github/ci/needs-rebuild.sh <image> <upstream github repo>
#
# Writes to $GITHUB_OUTPUT: `version` (the upstream release tag without its leading v, which is
# the tag the base image carries: 1.4.1) and `build` (true or false).
#
# A manual run always builds. A SCHEDULED run or a PUSH to main builds only when there is
# something to apply, because every image published as :latest restarts every server running it (FluxOS compares
# each app's tag digest every six hours and soft-redeploys onto a new one, players kicked), and a
# rebuild of unchanged inputs still gets a new digest. Two things make a scheduled run build:
#   1. upstream cut a new release: it differs from the com.runonflux.base-tag label of the
#      published :latest, or
#   2. main has a commit the published image does not have that touches an image INPUT (the
#      Dockerfile and what it COPYs). README, tests and .github changes do not count. A published
#      image with no revision label counts as pending. Needs the full git history.
set -euo pipefail

image="${1:?image}"
repo="${2:?upstream repo}"
out="${GITHUB_OUTPUT:-/dev/stdout}"

version="${FORCE_VERSION:-}"
if [ -z "${version}" ]; then
  # Authenticated when GITHUB_TOKEN is set: an anonymous call is limited per runner IP, which
  # the runners share, and a 403 there failed the weekly run (2026-12-15). Retries cover 403/5xx
  # too; if the token itself is refused, one anonymous attempt follows.
  url="https://api.github.com/repos/${repo}/releases/latest"
  retry=(--retry 4 --retry-delay 10 --retry-all-errors)
  release=""
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    echo "reading the newest release of ${repo}: with the workflow token"
    release="$(curl -fsSL "${retry[@]}" -H "Authorization: Bearer ${GITHUB_TOKEN}" "${url}")" || release=""
  fi
  if [ -z "${release}" ]; then
    echo "reading the newest release of ${repo}: anonymous"
    release="$(curl -fsSL "${retry[@]}" "${url}")"
  fi
  version="$(jq -r .tag_name <<<"${release}")"
fi
version="${version#v}"
[ -n "${version}" ] && [ "${version}" != null ] || { echo "::error::could not resolve a release of ${repo}"; exit 1; }
echo "version=${version}" >>"${out}"
echo "newest upstream release: ${version}"

# This image takes no package updates on a schedule, so a build is never FOR package
# updates: fresh is always false.
echo "fresh=false" >>"${out}"

# The revision the build records (FLUX_IMAGE_VERSION, the revision label, the commit tag): the
# last commit that touched an input, so a commit to CI, tests or docs builds the image already
# published - which .github/ci/publish-gate.sh refuses to push again.
input_revision="$(git log -1 --format=%H -- Dockerfile scripts)"
[ -n "${input_revision}" ] || input_revision="$(git rev-parse HEAD)"
echo "revision=${input_revision}" >>"${out}"
echo "image inputs last changed in ${input_revision:0:12}"

# A manual run always builds; a push or a scheduled run only when upstream or an input changed.
if [ "${GITHUB_EVENT_NAME:-}" = "workflow_dispatch" ] || [ -z "${GITHUB_EVENT_NAME:-}" ]; then
  echo "build=true" >>"${out}"
  echo "a ${GITHUB_EVENT_NAME:-manual} run: building"
  exit 0
fi

# The published :latest, read once. A failed read stops the check: deciding on a guess ("no
# label, so build") would publish on an ordinary week. Only a missing tag or repository reads
# as "nothing published".
published_json=""
published_err="$(mktemp)"
if published_json="$(docker buildx imagetools inspect "${image}:latest" --format '{{json .Image}}' 2>"${published_err}")"; then
  :
elif grep -qiE ': not found$|manifest unknown|repository does not exist' "${published_err}"; then
  published_json='{}'
else
  echo "::error::could not read ${image}:latest from the registry: $(tr '\n' ' ' <"${published_err}")"
  rm -f "${published_err}"
  exit 1
fi
rm -f "${published_err}"

labels="$(jq -r '.["linux/amd64"].config.Labels // .config.Labels // {}' <<<"${published_json}" 2>/dev/null || echo '{}')"
published_base="$(echo "${labels}" | jq -r '.["com.runonflux.base-tag"] // empty' 2>/dev/null || true)"
published_rev="$(echo "${labels}" | jq -r '.["org.opencontainers.image.revision"] // empty' 2>/dev/null || true)"

if [ "${published_base}" != "${version}" ]; then
  echo "build=true" >>"${out}"
  echo "upstream moved (${published_base:-none} -> ${version}): building"
  exit 0
fi

if [ -z "${published_rev}" ] || ! git cat-file -e "${published_rev}^{commit}" 2>/dev/null; then
  echo "build=true" >>"${out}"
  echo "published image has no usable revision label: building once to label it"
  exit 0
fi

if git diff --quiet "${published_rev}" HEAD -- Dockerfile scripts; then
  echo "build=false" >>"${out}"
  echo "nothing new since ${published_rev}: not publishing"
else
  echo "build=true" >>"${out}"
  echo "image inputs changed since ${published_rev}: building"
fi
