#!/usr/bin/env bash
# Real-Docker check of projects that define their own container: the right
# image, built with the right stage and arguments, with the checkout at the
# right path, and nothing outside ASTRA's boundary.
#
# Fixtures (docs/specs/2026-12-18-project-container-environments.md), kept in
# Tests/Fixtures/ContainerProjects:
#   F2 one stage          F8 dev container: build
#   F3 two stages         F9 dev container: boundary
#   F7 dev container: image   F14 two folders   F15 worktree
#
# The rows live in Tests/ContainerProjectMatrixTests.swift, so they go through
# the app's own resolver, build, planner and workspace tool. This script runs
# them and removes every image they made or downloaded. An image that was here
# before is left alone.
#
# Needs a local Docker, and network access for the base images on first run.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCKER_BIN="${DOCKER_BIN:-docker}"
JOBS="${ASTRA_SMOKE_BUILD_JOBS:-2}"

fail() { echo "docker_project_definition_smoke: $*" >&2; exit 1; }

command -v "$DOCKER_BIN" >/dev/null 2>&1 || { echo "docker_project_definition_smoke: Docker CLI not found: $DOCKER_BIN" >&2; exit 127; }
"$DOCKER_BIN" info >/dev/null 2>&1 || fail "Docker daemon is not available"

BASE_IMAGES=(alpine:3.20 python:3.12-slim)
# The names ASTRA gives these fixtures. A project of someone's own can have the
# same folder name, so what was here before this run is never touched.
# A list Docker could not give is a failure, never an empty list: cleanup would
# take what was here for something this run made.
fixture_images() {
  "$DOCKER_BIN" image ls --format '{{.Repository}}:{{.Tag}}' \
    | { grep -E '^astra-(f2-one-stage|f2b-occupied-workdir|f3-two-stages|f8-dev-container-build):def-[0-9a-f]{16}$' || [[ $? == 1 ]]; }
}
BEFORE="$(fixture_images)" || fail "Docker did not list its images"
made_images() {
  local image now
  now="$(fixture_images)" || return 1
  while read -r image; do
    [[ -n "$image" ]] || continue
    grep -Fxq -- "$image" <<<"$BEFORE" || echo "$image"
  done <<<"$now"
}

DOWNLOADED=()
for image in "${BASE_IMAGES[@]}"; do
  if ! reason="$("$DOCKER_BIN" image inspect "$image" 2>&1 >/dev/null)"; then
    grep -Eqi 'no such image|not known' <<<"$reason" || fail "Docker did not say whether $image is here: $reason"
    DOWNLOADED+=("$image")
  fi
done

cleanup() {
  local image
  while read -r image; do
    [[ -n "$image" ]] && "$DOCKER_BIN" image rm "$image" >/dev/null 2>&1 || true
  done < <(made_images)
  for image in "${DOWNLOADED[@]:-}"; do
    [[ -n "$image" ]] && "$DOCKER_BIN" image rm "$image" >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

cd "$ROOT"
LOG="$(mktemp)"
ASTRA_DOCKER_MATRIX=1 "$ROOT/script/swift_test.sh" -j "$JOBS" --filter ContainerProjectMatrixTests 2>&1 | tee "$LOG"
# A filter that matches nothing, or a skipped suite, also exits 0.
grep -Eq 'Test run with [1-9][0-9]* tests?.* passed' "$LOG" || fail "the matrix did not run"
! grep -q 'Suite "Container project matrix" skipped' "$LOG" || fail "the matrix was skipped"
rm -f "$LOG"

cleanup
LEFT="$(made_images)" || fail "Docker did not list its images after cleanup"
[[ -z "$LEFT" ]] || fail "images were left behind: $(tr '\n' ' ' <<<"$LEFT")"
echo "docker_project_definition_smoke: passed, no image left behind"
