#!/usr/bin/env bash
# Real-Docker check that the workspace container starts the same way for any
# image, and that the tool reaches the Docker endpoint ASTRA hands it.
#
# Fixtures (docs/specs/2026-12-18-project-container-environments.md):
#   F1 a public image used as is            F5 a minimal shell, no `sleep`, and no shell
#   F4 an entry point that is an application F6 a non-root default user
# plus an image that keeps its tools outside the standard PATH directories.
#
# Needs a local Docker and network access for the base images on first run.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCKER_BIN="${DOCKER_BIN:-docker}"
TOOL="${ASTRA_WORKSPACE_TOOL:-$ROOT/.build/debug/astra-workspace}"
PUBLIC_IMAGE="${ASTRA_ANY_IMAGE_SMOKE_PUBLIC_IMAGE:-python:3.12-slim}"
PREFIX="astra-any-image-smoke"
CONTAINER="$PREFIX-container"

fail() { echo "docker_any_image_smoke: $*" >&2; exit 1; }

command -v "$DOCKER_BIN" >/dev/null 2>&1 || { echo "docker_any_image_smoke: Docker CLI not found: $DOCKER_BIN" >&2; exit 127; }
"$DOCKER_BIN" info >/dev/null 2>&1 || fail "Docker daemon is not available"

cd "$ROOT"
if [[ "$TOOL" = "$ROOT/.build/debug/astra-workspace" ]]; then
  swift build --product astra-workspace >/dev/null
fi
[[ -x "$TOOL" ]] || { echo "docker_any_image_smoke: astra-workspace helper is not executable: $TOOL" >&2; exit 127; }

# The endpoint the person's Docker uses now. The tool runs with an empty client
# config, so this is the only thing that tells it where that Docker is.
# Every run below also inherits a DOCKER_HOST for a machine that does not exist:
# the tool must ignore it.
ENDPOINT="$("$DOCKER_BIN" context inspect --format '{{.Endpoints.docker.Host}}')"
case "$ENDPOINT" in
  unix://*) ;;
  *) fail "the current Docker endpoint is not a local socket: $ENDPOINT" ;;
esac

WORK="$(mktemp -d)"
IMAGES=()
cleanup() {
  "$DOCKER_BIN" rm -f "$CONTAINER" >/dev/null 2>&1 || true
  for image in "${IMAGES[@]:-}"; do
    [[ -n "$image" ]] && "$DOCKER_BIN" image rm "$image" >/dev/null 2>&1 || true
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

WORKSPACE="$WORK/workspace"
mkdir -p "$WORKSPACE" "$WORK/docker-client"
printf '%s\n' "workspace-ok" > "$WORKSPACE/marker.txt"
printf '%s\n' '{"auths":{}}' > "$WORK/docker-client/config.json"

# Sets FIXTURE to the built tag. Not a command substitution: cleanup has to see
# the list grow, and a failed build has to stop the script.
FIXTURE=""
build_fixture() {
  local name="$1" dockerfile="$2" tag="$PREFIX-$1:local" context="$WORK/image-$1"
  mkdir -p "$context"
  printf '%s\n' "$dockerfile" > "$context/Dockerfile"
  printf '%s\n' "fixture" > "$context/marker"
  "$DOCKER_BIN" build -q -t "$tag" "$context" >/dev/null || fail "could not build fixture $name"
  IMAGES+=("$tag")
  FIXTURE="$tag"
}

# Runs one workspace_shell command in IMAGE through the tool and prints the
# tool's reply. The container is created by the tool and stopped when it exits.
OUTPUT=""
SECONDS_TAKEN=0
run_in() {
  local image="$1" command="$2" started
  started="$(date +%s)"
  OUTPUT="$(
    printf '%s\n' \
      '{"jsonrpc":"2.0","id":1,"method":"initialize"}' \
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"workspace_shell\",\"arguments\":{\"command\":\"$command\",\"timeout_seconds\":60}}}" \
    | env \
        ASTRA_WORKSPACE_DOCKER_EXECUTABLE="$DOCKER_BIN" \
        ASTRA_WORKSPACE_DOCKER_IMAGE="$image" \
        ASTRA_WORKSPACE_DOCKER_CONTAINER="$CONTAINER" \
        ASTRA_WORKSPACE_DOCKER_WORKDIR="/workspace" \
        ASTRA_WORKSPACE_DOCKER_NETWORK="bridge" \
        ASTRA_WORKSPACE_DOCKER_MOUNTS="[{\"hostPath\":\"$WORKSPACE\",\"containerPath\":\"/workspace\",\"access\":\"rw\",\"role\":\"workspace\"}]" \
        ASTRA_WORKSPACE_DOCKER_ENV='{}' \
        ASTRA_WORKSPACE_TASK_ID="any-image-smoke-task" \
        ASTRA_WORKSPACE_RUN_ID="any-image-smoke-run" \
        DOCKER_CONFIG="$WORK/docker-client" \
        ASTRA_WORKSPACE_DOCKER_HOST="$ENDPOINT" \
        DOCKER_HOST="tcp://192.0.2.1:2375" \
        "$TOOL" | sed 's#\\/#/#g'
  )"
  SECONDS_TAKEN=$(( $(date +%s) - started ))
  # `--rm` removes the container shortly after it stops.
  local attempt
  for attempt in 1 2 3 4 5 6; do
    [[ -z "$("$DOCKER_BIN" ps -aq --filter "name=^${CONTAINER}$")" ]] && return 0
    sleep 0.5
  done
  fail "$image: the workspace container was left behind"
}

expect() {
  local label="$1" needle="$2"
  grep -Fq -- "$needle" <<<"$OUTPUT" || { echo "$OUTPUT" >&2; fail "$label: expected output not found: $needle"; }
}

refuse() {
  local label="$1" needle="$2"
  ! grep -Fq -- "$needle" <<<"$OUTPUT" || { echo "$OUTPUT" >&2; fail "$label: unexpected output: $needle"; }
}

# F1: a public image, used as is.
# The reply repeats the command's text, so each check looks for something only
# running the command can print.
"$DOCKER_BIN" image inspect "$PUBLIC_IMAGE" >/dev/null 2>&1 || "$DOCKER_BIN" pull -q "$PUBLIC_IMAGE" >/dev/null
run_in "$PUBLIC_IMAGE" 'python --version && cat /workspace/marker.txt && printf written > /workspace/f1.txt'
expect "F1 public image" "Python 3."
expect "F1 public image" "workspace-ok"
[[ "$(cat "$WORKSPACE/f1.txt")" = "written" ]] || fail "F1 public image: the write did not reach the workspace folder"
# With an init process at PID 1, stopping does not wait out Docker's 10 s grace period.
(( SECONDS_TAKEN < 9 )) || fail "F1 public image: start, one command and stop took ${SECONDS_TAKEN}s"
echo "ok  F1 public image ($PUBLIC_IMAGE, ${SECONDS_TAKEN}s)"

# F4: the image's entry point is an application.
build_fixture entrypoint 'FROM alpine:3.20
ENTRYPOINT ["/bin/echo", "i-am-an-application"]'
F4="$FIXTURE"
run_in "$F4" 'echo shell-$((40+2)) && cat /workspace/marker.txt'
expect "F4 application entry point" "shell-42"
expect "F4 application entry point" "workspace-ok"
refuse "F4 application entry point" "i-am-an-application"
echo "ok  F4 application entry point"

# F5a: a minimal (busybox) shell.
build_fixture minimal 'FROM alpine:3.20'
F5="$FIXTURE"
run_in "$F5" 'echo minimal-$((40+2)) && ps -o pid,comm | head -3'
expect "F5 minimal shell" "minimal-42"
echo "ok  F5 minimal shell"

# F5b: no shell at all. The first command must say so in plain words.
build_fixture noshell 'FROM scratch
COPY marker /marker'
F5N="$FIXTURE"
run_in "$F5N" 'echo unreachable'
expect "F5 no shell" "has no shell"
refuse "F5 no shell" "OCI runtime"
echo "ok  F5 no shell is reported"

# F5c: a shell and no `sleep`. The container must stay up all the same.
build_fixture nosleep 'FROM alpine:3.20
RUN rm -f /bin/sleep'
F5S="$FIXTURE"
run_in "$F5S" '! command -v sleep && echo no-sleep-$((40+2))'
expect "F5 no sleep" "no-sleep-42"
echo "ok  F5 an image without sleep stays up"

# F6: the image's default user is not root.
build_fixture nonroot 'FROM alpine:3.20
RUN adduser -D -u 1234 app
USER app'
F6="$FIXTURE"
run_in "$F6" 'id -u && printf nonroot-$((40+2)) > /workspace/f6.txt && cat /workspace/f6.txt'
expect "F6 non-root user" "1234"
expect "F6 non-root user" "nonroot-42"
echo "ok  F6 non-root user"

# Tools outside the standard directories stay on PATH.
build_fixture toolpath 'FROM alpine:3.20
ENV PATH=/opt/tooling/bin:$PATH
RUN mkdir -p /opt/tooling/bin \
  && printf "#!/bin/sh\necho tooling-ok\n" > /opt/tooling/bin/mytool \
  && chmod +x /opt/tooling/bin/mytool'
FP="$FIXTURE"
run_in "$FP" 'command -v mytool && mytool'
expect "image PATH" "/opt/tooling/bin/mytool"
expect "image PATH" "tooling-ok"
echo "ok  image PATH is kept"

echo "docker_any_image_smoke: passed on $ENDPOINT"
