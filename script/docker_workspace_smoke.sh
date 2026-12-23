#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCKER_BIN="${DOCKER_BIN:-docker}"
TOOL="${ASTRA_WORKSPACE_TOOL:-$ROOT/.build/debug/astra-workspace}"
TAG="${ASTRA_DOCKER_WORKSPACE_SMOKE_IMAGE:-astra-workspace-smoke:local}"

if ! command -v "$DOCKER_BIN" >/dev/null 2>&1; then
  echo "docker_workspace_smoke: Docker CLI not found: $DOCKER_BIN" >&2
  exit 127
fi

if ! "$DOCKER_BIN" info >/dev/null 2>&1; then
  echo "docker_workspace_smoke: Docker daemon is not available" >&2
  exit 1
fi

cd "$ROOT"
if [[ "$TOOL" = "$ROOT/.build/debug/astra-workspace" ]]; then
  swift build --product astra-workspace >/dev/null
fi
if [[ ! -x "$TOOL" ]]; then
  echo "docker_workspace_smoke: astra-workspace helper is not executable: $TOOL" >&2
  exit 127
fi

TMPDIR="$(mktemp -d)"
# Its own name, never one this shell was given: that would be a task's container.
CONTAINER="astra-workspace-smoke"
cleanup() {
  "$DOCKER_BIN" rm -f "$CONTAINER" >/dev/null 2>&1 || true
  "$DOCKER_BIN" image rm "$TAG" >/dev/null 2>&1 || true
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

WORKSPACE="$TMPDIR/workspace"
GCLOUD="$TMPDIR/gcloud"
DOCKER_CONFIG_DIR="$TMPDIR/docker-client"
IMAGE_CONTEXT="$TMPDIR/image"
mkdir -p "$WORKSPACE" "$GCLOUD" "$DOCKER_CONFIG_DIR" "$IMAGE_CONTEXT"
printf '%s\n' "workspace-ok" > "$WORKSPACE/marker.txt"
printf '%s\n' '{"client_id":"astra-smoke","client_secret":"redacted","refresh_token":"redacted","type":"authorized_user"}' \
  > "$GCLOUD/application_default_credentials.json"
printf '%s\n' '{"auths":{}}' > "$DOCKER_CONFIG_DIR/config.json"

cat > "$IMAGE_CONTEXT/Dockerfile" <<'DOCKERFILE'
FROM alpine:3.20
RUN mkdir -p /opt/workspace/.venv/bin /workspace \
  && printf '#!/bin/sh\nprintf "dbt-core: smoke\\n"\n' > /opt/workspace/.venv/bin/dbt \
  && chmod +x /opt/workspace/.venv/bin/dbt
WORKDIR /workspace
DOCKERFILE

"$DOCKER_BIN" build -t "$TAG" "$IMAGE_CONTEXT" >/dev/null

MOUNTS_JSON="[{\"hostPath\":\"$WORKSPACE\",\"containerPath\":\"/workspace\",\"access\":\"rw\",\"role\":\"workspace\"},{\"hostPath\":\"$GCLOUD\",\"containerPath\":\"/root/.config/gcloud\",\"access\":\"ro\",\"role\":\"credential\"}]"
CONTAINER_ENV_JSON='{"CLOUDSDK_CONFIG":"/root/.config/gcloud","GOOGLE_APPLICATION_CREDENTIALS":"/root/.config/gcloud/application_default_credentials.json"}'

export ASTRA_WORKSPACE_DOCKER_EXECUTABLE="$DOCKER_BIN"
export ASTRA_WORKSPACE_DOCKER_IMAGE="$TAG"
export ASTRA_WORKSPACE_DOCKER_CONTAINER="$CONTAINER"
export ASTRA_WORKSPACE_DOCKER_WORKDIR="/workspace"
export ASTRA_WORKSPACE_DOCKER_NETWORK="bridge"
export ASTRA_WORKSPACE_DOCKER_MOUNTS="$MOUNTS_JSON"
export ASTRA_WORKSPACE_DOCKER_ENV="$CONTAINER_ENV_JSON"
export ASTRA_WORKSPACE_TASK_ID="docker-smoke-task"
export ASTRA_WORKSPACE_RUN_ID="docker-smoke-run"
export DOCKER_CONFIG="$DOCKER_CONFIG_DIR"

# The app makes the container and the tool runs commands in it, so the script
# stands in for the app here. What the app makes is checked by
# script/docker_project_definition_smoke.sh.
"$DOCKER_BIN" run -d -i --init --name "$ASTRA_WORKSPACE_DOCKER_CONTAINER" --workdir /workspace \
  --volume "$WORKSPACE:/workspace:rw" --volume "$GCLOUD:/root/.config/gcloud:ro" \
  --env CLOUDSDK_CONFIG=/root/.config/gcloud \
  --env GOOGLE_APPLICATION_CREDENTIALS=/root/.config/gcloud/application_default_credentials.json \
  --env PATH=/opt/workspace/.venv/bin:/usr/bin:/bin \
  --entrypoint sh "$TAG" -c 'while :; do sleep 3600; done' >/dev/null

SUCCESS_COMMAND='pwd && command -v dbt && dbt --version && test -r $GOOGLE_APPLICATION_CREDENTIALS && cat /workspace/marker.txt && printf container-write > /workspace/container-write.txt && cat /workspace/container-write.txt'
FAILURE_COMMAND='printf expected-failure >&2; exit 17'

OUTPUT="$(
  printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"workspace_shell\",\"arguments\":{\"command\":\"$SUCCESS_COMMAND\",\"timeout_seconds\":30}}}" \
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"workspace_shell\",\"arguments\":{\"command\":\"$FAILURE_COMMAND\",\"timeout_seconds\":30}}}" \
  | "$TOOL"
)"
NORMALIZED_OUTPUT="$(printf '%s' "$OUTPUT" | sed 's#\\/#/#g')"

require_output() {
  local needle="$1"
  if ! grep -Fq "$needle" <<<"$NORMALIZED_OUTPUT"; then
    echo "docker_workspace_smoke: expected output not found: $needle" >&2
    echo "$OUTPUT" >&2
    exit 1
  fi
}

require_output '"name":"workspace_shell"'
require_output '/workspace'
require_output '/opt/workspace/.venv/bin/dbt'
require_output 'dbt-core: smoke'
require_output 'workspace-ok'
require_output 'container-write'
require_output 'exit_code: 17'
require_output 'expected-failure'

# The same tool typed in a shell: the command's own output and exit code, from
# the folder that matches the caller's, and a job followed to its end.
expect() {
  if [[ "$2" != "$3" ]]; then
    echo "docker_workspace_smoke: $1: expected '$3', got '$2'" >&2
    exit 1
  fi
}
mkdir -p "$WORKSPACE/sub"
cd "$WORKSPACE/sub"
expect "command line output" "$("$TOOL" exec -- 'pwd && cat ../marker.txt' </dev/null)" $'/workspace/sub\nworkspace-ok'
STATUS=0
"$TOOL" exec -- "$FAILURE_COMMAND" </dev/null >/dev/null 2>&1 || STATUS=$?
expect "command line exit code" "$STATUS" 17
STATUS=0
"$TOOL" exec -- 'dbt build' </dev/null >/dev/null 2>&1 || STATUS=$?
expect "command line refusal" "$STATUS" 2
JOB="$("$TOOL" job start --label smoke -- 'echo from-the-job; exit 0' </dev/null | sed -n 's/^job_id: //p')"
[[ -n "$JOB" ]] || { echo "docker_workspace_smoke: the job gave no id" >&2; exit 1; }
"$TOOL" job wait "$JOB" --max-wait 20 </dev/null | grep -Fq 'status: succeeded' \
  || { echo "docker_workspace_smoke: the job did not succeed" >&2; exit 1; }
"$TOOL" job tail "$JOB" </dev/null | grep -Fq from-the-job || { echo "docker_workspace_smoke: the job's output is missing" >&2; exit 1; }
cd "$ROOT"

if [[ "$("$DOCKER_BIN" inspect -f '{{.State.Running}}' "$ASTRA_WORKSPACE_DOCKER_CONTAINER")" != "true" ]]; then
  echo "docker_workspace_smoke: the tool stopped or removed a container that is not its own" >&2
  exit 1
fi

if [[ "$(cat "$WORKSPACE/container-write.txt")" != "container-write" ]]; then
  echo "docker_workspace_smoke: container write did not reach the mounted workspace" >&2
  exit 1
fi

echo "docker_workspace_smoke: passed"
