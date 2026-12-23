#!/usr/bin/env bash
# Real-Docker check of the containers ASTRA makes: the right image, built with
# the right stage and arguments, with the checkout at the right path, setup run
# once, the same container for a task's next message, and nothing outside
# ASTRA's boundary. Any image has to work, also one with an application as its
# entry point, a minimal shell, no `sleep` or a user that is not root.
#
# Fixtures (docs/specs/2026-12-18-project-container-environments.md), kept in
# Tests/Fixtures/ContainerProjects:
#   F1 public image       F4 application entry point
#   F5 minimal shell      F6 user that is not root
#   F2 one stage          F8 dev container: build
#   F3 two stages         F9 dev container: boundary
#   F7 dev container: image   F14 two folders   F15 worktree
#   F10 dev container: features
#   F11 Compose with a database   F13 dev container over Compose
#
# F10 runs twice: without the dev container build tool, where the features are
# left out, and with it, where the tool builds the image. The second needs the
# tool (`npm install -g @devcontainers/cli`), or its path in
# ASTRA_DEVCONTAINER_TOOL, and is reported as skipped without it.
#
# The rows live in Tests/ContainerProjectMatrixTests.swift, so they go through
# the app's own resolver, build, planner and workspace tool. This script runs
# them and removes what they made or downloaded: the containers, networks and
# volumes that carry the matrix's own label, and the images. An image that was here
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

BASE_IMAGES=(alpine:3.20 python:3.12-slim redis:7-alpine)
# The names ASTRA gives these fixtures. A project of someone's own can have the
# same folder name, so what was here before this run is never touched.
# A list Docker could not give is a failure, never an empty list: cleanup would
# take what was here for something this run made.
fixture_images() {
  "$DOCKER_BIN" image ls --format '{{.Repository}}:{{.Tag}}' \
    | { grep -E '^astra-(f2-one-stage|f2b-occupied-workdir|f3-two-stages|f8-dev-container-build|f10-dev-container-features|f11-compose-database|project):def-[0-9a-f]{16}$' || [[ $? == 1 ]]; }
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

# Everything the app labels, under the name only the matrix uses for itself.
LABEL="label=com.coral.astra.app=matrix"
made_labelled() {
  "$DOCKER_BIN" ps -aq --filter "$LABEL" || return 1
  "$DOCKER_BIN" network ls -q --filter "$LABEL" || return 1
  "$DOCKER_BIN" volume ls -q --filter "$LABEL"
}

cleanup() {
  local image
  "$DOCKER_BIN" ps -aq --filter "$LABEL" | xargs -n1 "$DOCKER_BIN" rm -f -v >/dev/null 2>&1 || true
  "$DOCKER_BIN" network ls -q --filter "$LABEL" | xargs -n1 "$DOCKER_BIN" network rm >/dev/null 2>&1 || true
  "$DOCKER_BIN" volume ls -q --filter "$LABEL" | xargs -n1 "$DOCKER_BIN" volume rm >/dev/null 2>&1 || true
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
LEFT="$(made_labelled)" || fail "Docker did not list what the matrix made after cleanup"
[[ -z "$LEFT" ]] || fail "containers, networks or volumes were left behind: $(tr '\n' ' ' <<<"$LEFT")"
echo "docker_project_definition_smoke: passed, nothing left behind"
