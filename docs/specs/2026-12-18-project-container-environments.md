# Project container environments

Status: written 2026-12-18. PR 1 is built in the PR that adds this file; PR 2, PR 3 and PR 4 are
built, each in its own; the other increments are not. The four recommendations in "Decisions for the owner" are the basis for the work. Each
increment is its own PR.

This plan is for any project that uses Docker, not for one repository. A production workspace is
used as evidence and as one test case among the fixtures in "Validation fixtures". It is called
"the reference workspace" here; workspace, repository and folder names are left out because this
repository is public, and production evidence is given by short task ID.

## Goal

Anyone can open a workspace whose project defines a container, choose **Container**, and work the
way they do on the host: the agent's project commands (builds, tests, `dbt`, `npm`, `make`) run
inside the project's own container, with any provider, on any local Docker, and with no Docker
steps for the person to sequence.

The project shapes this covers:

| Project has | Covered by |
| --- | --- |
| A ready-made image and no files (`python:3.12`, a team image in a registry) | PR 1 |
| A `Dockerfile` or `Containerfile`, one stage or several | PR 2 |
| A dev container definition that names an image or a Dockerfile build | PR 2 |
| A dev container definition that uses features | PR 7 |
| A Compose file, alone or named by a dev container definition | PR 6 |

## Current state

### What ASTRA does

ASTRA separates two questions: where the AI provider runs, and where project commands run.

| Mode | Provider | Project commands | Reachable |
| --- | --- | --- | --- |
| Host | macOS | macOS | Yes. Default. |
| Container | macOS | Docker image, through the `workspace_shell` and `workspace_job_*` MCP tools | Yes, for one kind of image only |
| Provider in container | Docker image | Docker image | No. The planner supports it; no app code selects it. Only tests do. |

In Container mode ASTRA removes the provider's own shell tool, mounts the checkout at `/workspace`
and the task folder at `/astra/task`, optionally mounts Google Application Default Credentials
read-only, and keeps GitHub, Jira, gcloud, SSH, browser and Keychain work on the host behind the
host-control tools. It refuses privileged containers, host networking, a mounted Docker socket and
remote Docker contexts.

Owners today:

- `WorkspaceExecutionEnvironment` (ASTRACore): the saved environment. Stored as JSON on the
  workspace (default) and on the task and run (snapshot).
- `DockerWorkspaceDiscoveryService`: looks for `Dockerfile`, a Compose file and
  `.devcontainer/devcontainer.json`. It checks that the files exist. It does not read them.
- `DockerExecutionPlanner`: mount plan and launch plan. It accepts `docker_image` and `dockerfile`
  and rejects `docker_compose`, `devcontainer` and `docker_container` as "discovered but not
  runnable yet".
- `DockerImageBuildService`: `docker build -t astra-<folder>:latest -f <Dockerfile> <folder>`.
- `DockerReadinessService`: decides whether Docker is local.
- `astra-workspace` (`Tools/WorkspaceToolSupport`): the MCP server the provider starts. It creates
  the container on the first command, runs each command with `docker exec`, and stops the container
  when the provider exits.
- `WorkspaceDockerViewModel` and `WorkspaceDockerSectionView`: the rows in the Environment box.

### What goes wrong, for any project

Found by reading the code:

1. **Only one image can be chosen.** The picker lists loaded images named `astra-<folder>`. A
   project that uses a ready-made image has no way to name it, and ASTRA never pulls.
2. **A Dockerfile is built at its last stage.** The build has no `--target`, context or build
   arguments. A multi-stage Dockerfile usually ends in its deployment stage.
3. **Definitions are detected and not read.** A dev container definition or a Compose file shows
   up as "Detected" and changes nothing.
4. **The checkout is always at `/workspace`.** A project that expects another path breaks.
5. **An image's entry point is not overridden.** The container is started as `<image> sh -c …`.
   An image whose entry point is its application runs the application with those words as
   arguments, and the container does not stay up.
6. **Local Docker is recognized by name.** Only the contexts `default` and `desktop-linux` count
   as local. Colima, OrbStack, Rancher Desktop and Podman use other names for a socket on the same
   Mac and are refused as remote.
7. **No setup and no memory.** The container is created per run and removed when the run ends.
   Volumes and setup commands a project declares are not applied, so whatever a run installs is
   gone on the next message.
8. **Not every provider.** The container tools reach the provider only over MCP. Claude Code and
   Codex can take them, and Copilot when its CLI accepts an extra MCP file. Antigravity, Cursor and
   OpenCode cannot, and a launch with them is blocked (`missingDockerWorkspaceShell`).
9. **Manual sequence.** The person has to press Build, wait, pick the image, and connect
   credentials, in that order.
10. **Parts ASTRA must not run are invisible.** A definition can ask for privileged mode, host
    networking or the Docker socket. ASTRA refuses them, correctly, and nothing says which parts of
    a project were left out.

### What happened on the reference workspace

Its repository has a multi-stage `Dockerfile`, a dev container definition and a Compose file; the
daily work is dbt against BigQuery. Container mode was tried in July on two tasks (51D4AD42,
12460E5D): 27 runs, 10 of which stopped before the agent started. The workspace went back to Host
and has stayed there. The records match the list above:

- Finding 2: a run in 12460E5D reports `gcloud not found` in the container. The development stage
  installs it; the stage that was built does not.
- Finding 4: 128 places in the repository use the path its definition names, including dbt
  local-package paths. A run in 51D4AD42 rewrote a dbt link and one in 12460E5D left a dbt
  dependency file modified to work around `/workspace`.
- Finding 7: the project keeps its virtual environment in a named volume filled by a setup
  command. Without the volume, a setup command would overwrite the host's macOS virtual
  environment with Linux binaries.
- Finding 8: most of this workspace's recent runs use Antigravity.
- Finding 9: the failed launches include "image is not loaded", "credentials are not connected to
  the selected Docker environment" and "Docker is not running".
- Finding 10: its Compose service and its dev container features ask for all three things ASTRA
  refuses.

### The Environment box today

For a workspace with a container definition the box shows up to eight Docker rows:

| Row | Kind |
| --- | --- |
| Run new tasks in | Picker: Host, plus one entry per loaded image |
| Provider | Fact |
| Workspace commands | Fact |
| Host capabilities | Fact (Container mode) |
| GCP credentials | Toggle (Container mode) |
| Build workspace image | Button |
| Docker problem | Button (when Docker does not answer) |
| Detected | Fact: "Compose, Dev Container" |

One picker, three actions and four facts. The person decides whether to build, when to build, which
image to pick and whether to connect credentials. Only the first choice, Host or Container, is
theirs to make; the project or ASTRA already knows the answer to the rest.

## First principles

1. **Thinking and executing are separate.** The provider can stay on the host while every project
   command runs in the container. That is what "working inside the container" means for the
   person, and it keeps provider sign-in, host capabilities and credentials under ASTRA. Moving the
   provider into the container would need each provider's CLI and sign-in inside every project
   image and would cut it off from the host capabilities.
2. **The project defines its environment.** Which image, which stage, which path, which volumes,
   which variables and which setup command are facts about the project. Where the repository
   writes them down, ASTRA reads them. It does not guess them and does not ask the person for
   them. Where a project declares nothing, Docker's own defaults apply.
3. **Read standard formats with the standard tools.** Compose files are resolved by
   `docker compose config`, and dev container features are built by the dev container build tool.
   ASTRA does not write a second Compose or features implementation.
4. **An environment has a lifetime.** It is built once, set up once, reused, and rebuilt when its
   definition changes. Something has to own that lifetime and be able to say what state it is in.
5. **The route into the container must not depend on the provider,** and "local Docker" must not
   depend on which Docker product is installed.
6. **The person makes one choice.** Host or Container. Everything after that is work ASTRA does and
   reports, or a problem ASTRA names with its fix. A second choice appears only where the project
   itself is ambiguous.
7. **The boundary stays ASTRA's.** A project file cannot widen it. What a definition asks for
   beyond the boundary is left out and reported, never granted silently and never dropped silently.

## Root cause

ASTRA models a container environment as **an image it expects the person to prepare**. It should be
**the project's declared environment, owned by ASTRA from definition to teardown**.

The findings follow from that one model:

| Findings | Why the model produces them |
| --- | --- |
| 1 to 4: one image, last stage, definitions unread, fixed path | The saved environment has no field for a build stage, a build context, volumes, variables or setup. Discovery has nothing to fill, so it only checks that files exist, and the build and the mount fall back to constants. |
| 5, 7: entry point, no setup, no memory | Nothing on the ASTRA side owns the container. The MCP helper of one run creates it and stops it. There is no place for "start it correctly", "set up once" or "reuse" to live. |
| 6, 8: local Docker by name, MCP only | The feature was built against one Docker product and one transport, and both became the definition. |
| 9: manual sequence, eight rows | With no owner there is no environment state. The box shows the steps instead, and the person performs them. |
| 10: left-out parts are invisible | The definition is never read, so there is nothing to report against. |

## Target behaviour

### Where the environment comes from

A workspace folder's environment is resolved in this order. The first that applies wins.

| Order | Source | What ASTRA takes from it |
| --- | --- | --- |
| 1 | Dev container definition (`.devcontainer/devcontainer.json`, `.devcontainer.json`, `.devcontainer/<name>/devcontainer.json`) | Image or Dockerfile build (stage, context, arguments), or the Compose service it names; workspace path; named volumes; variables; create and start commands; user |
| 2 | Compose file at the folder root | The service that builds from, or mounts, the workspace: its image or build, working directory, variables, named volumes, and the services it depends on |
| 3 | `Dockerfile` or `Containerfile` at the folder root | The build, at its last stage unless one is chosen in the expanded row; mounted at the image's working directory when that is an empty folder, else `/workspace` |
| 4 | An image the person names | The image, pulled if missing; mounted as in 3 |

The project is ambiguous in three cases, and only then does the picker list more than "Container":
several dev container definitions, several Compose services that could be the workspace, or
several workspace folders that each define an environment.

Left out and reported, for every source: privileged mode, added capabilities, security options,
host networking, the Docker socket, bind mounts of host paths outside the workspace, published
ports, commands meant to run on the host (`initializeCommand`), and a named user the image does not
have.

### What choosing Container does

- ASTRA builds or pulls the image the first time a task needs it and whenever the definition
  changes. No Build step.
- The checkout is mounted at the path the source gives. Declared named volumes are created and
  mounted.
- The container is started with the entry point overridden, so any image stays up and takes
  commands. An image with no shell is reported as unusable for commands.
- The create command runs once per environment; the start command runs each time the container
  starts.
- One container serves a task across its runs. It is stopped when a run ends and started again for
  the next one.
- Credentials the project needs are connected when they exist on the Mac, as launch preflight
  already does for Google credentials.
- Commands reach the container over MCP where the provider takes MCP, and over a shell command
  where it does not.
- Any Docker whose socket is on this Mac is local, whatever its context is called.
- A task shows the preparation as it happens, and a failed step stops the launch with that step's
  output.

### The Environment box after

| State | Docker rows |
| --- | --- |
| Nothing in the workspace defines a container | None. `Run in a container…` in the box's add menu is how a person names an image |
| Environment found, Host selected | `Run new tasks in · Host` (picker: Host, Container) |
| Container selected | `Run new tasks in · Container · Ready` (or `Building…`, `Setting up…`) |
| Container selected, something is wrong | The row above, plus one tinted row naming the problem and its one fix (`Start Docker`, `Sign in to Google Cloud`, `Retry`) |

One picker, no standing actions. The row expands in place to the facts that are rows today: source,
image, mounted path, volumes, connected credentials, and what was left out and why. The Build
button, the image list, the Detected row, the Provider and Workspace commands rows, the Host
capabilities row and the credential toggle go away. Changing the build stage and disconnecting
credentials stay possible from the expanded row.

This follows `docs/design-system/lean-ui-system.md` ("State is a row; a verb is a button", "Expand
in place") and the `Runs in` row and `Run in a container…` entry of the
[context rail v2 spec](2026-10-26-workspace-context-rail-v2.md).

## Validation fixtures

Generic small projects used by every increment. None is taken from a real repository. PR 1's are a
few lines each and live in its script; the ones with project files go in
`Tests/Fixtures/ContainerProjects`, starting with PR 2.

| # | Fixture | Proves |
| --- | --- | --- |
| F1 | Named public image, no files | Naming and pulling an image |
| F2 | One-stage `Dockerfile` | The simplest build |
| F3 | Two-stage `Dockerfile`; only the first stage holds a marker | Stage selection |
| F4 | Image whose entry point is an application | Entry point override |
| F5 | Image with a minimal shell (Alpine), one without `sleep`, and one with no shell | Shell handling, the keep-alive, and the "no shell" report |
| F6 | Image with a non-root default user | File ownership in the mounted checkout |
| F7 | Dev container: image only | The smallest definition |
| F8 | Dev container: Dockerfile build with a stage, a workspace path, a named volume, variables, create and start commands | The full definition path |
| F9 | Dev container asking for privileged mode, the Docker socket, a host bind mount and a published port | Each is left out and reported; none is applied |
| F10 | Dev container with features | PR 7 |
| F11 | Compose: an app service that mounts the workspace and depends on a database service | PR 6 |
| F12 | Compose: two services that could each be the workspace | The one ambiguity prompt |
| F13 | Dev container naming a Compose service | PR 6 |
| F14 | Two workspace folders, one with a definition | Folder resolution and mounts |
| F15 | A task in a worktree | Checkout mounted at the definition's path; separate volumes |

Two layers of checks:

- **In CI.** Unit tests with a fake Docker runner. GitHub's macOS runners have no Docker, so these
  assert the exact Docker commands ASTRA would issue and how it reads their answers.
- **Against real Docker, run locally.** `script/docker_any_image_smoke.sh` (until PR 3, which moves
  its fixtures to `script/docker_project_definition_smoke.sh`) runs the fixtures
  through the workspace tool, beside the older `script/docker_workspace_smoke.sh`. Each PR pastes
  its output. It is run on Docker Desktop and, where one is installed, on one other local runtime
  (Colima or OrbStack).

The reference workspace is checked by hand at the end of PR 3, as a real project beside the
fixtures.

## Increments

Sequential, because they touch the same planner and tool files. None changes a SwiftData schema:
the environment is a JSON string and every new field is optional, so saved environments and the
July task snapshots decode unchanged and keep their old behaviour. Every increment keeps the
privileged, host network, Docker socket and forbidden-mount refusals, and has a test that says so.

### PR 1. Any local Docker, any image

- Local Docker is decided by the context's endpoint (a socket on this machine), not its name.
- The endpoint that was checked is handed to the workspace tool as `ASTRA_WORKSPACE_DOCKER_HOST`.
  The tool runs with an empty Docker client configuration, so without this it always used Docker's
  default socket path, which is not where every local runtime listens. The tool accepts only a
  local socket and ignores any other `DOCKER_HOST` it inherits.
- The refusal to mount a Docker socket covers the sockets of every local runtime, not only Docker
  Desktop's.
- The workspace container is started with the entry point overridden and `--init`.
- The image's own `PATH` is kept behind ASTRA's project directories, so tools an image installs
  outside the standard directories are found.
- Preparation checks the image has a shell and reports it when it does not. A command that finds
  the container gone says why (no shell, or the container stopped) and the next command starts a
  new container.
- `Run in a container…` lets a person name an image. ASTRA validates the reference, pulls it when
  it is not loaded, and saves it as the workspace's environment.

Validation: readiness tests for Docker Desktop, Colima, OrbStack, Rancher Desktop and Podman
endpoints, and for a TCP or SSH endpoint (still refused). Tool tests for the start command, with a
stand-in `docker` that records each call and the endpoint it was given. Fixtures F1, F4, F5, F6
against real Docker in `script/docker_any_image_smoke.sh`.

Not covered by PR 1, and stated so the next increments pick it up:

- The real-Docker run was on Docker Desktop only. A second runtime was simulated by a context
  with another name pointing at the same socket, which proves the name no longer matters but not
  that a socket under another runtime's folder is reachable from inside the provider's sandbox.
- A named image that is later removed from Docker shows as unavailable; it is not pulled again
  automatically. PR 3 owns preparation at launch.
- Switching back to Host forgets the named image, because the workspace stores one environment.
  PR 5 gives the box one row that remembers it.

### PR 1b. A second message in a container task

Found by running PR 1 in the app; it predates PR 1. When a run that used a tool ends, ASTRA frees
the workspace only once it can show that nothing the run started is still working. On the host it
asks the Mac's process table. For a container it never asks anything: `AgentRuntimeProcessRunner`
observes survivors only when the environment is the host, and `RuntimeReservationRelease` holds
every container run. So a container task accepts one message. After it, the task shows `Recovery
blocked`, `Check again` cannot help, and every other task in that workspace waits until a person
opens `Review workspace` and presses `Start now`.

- PR 1 already stops the run's container by name once its provider ends
  (`DockerWorkspaceContainerStop`). Its answer becomes part of the receipt, saved with the exit
  proof (`RuntimeExecutionStopProof.container`).
- "Gone" from Docker plus a clean process table on the Mac is the same proof a host run gives, and
  the run's reservation ends with the run. Neither answer stands in for the other.
- "Gone" counts only from the Docker the run started on. The launch check follows a shared link such
  as `/var/run/docker.sock` to the socket behind it, and a managed job records that socket.
- No answer from Docker holds the workspace for other tasks, as today. The task itself takes the
  next message of the person, like a host task whose tools ASTRA could not confirm: the provider
  ran on the Mac and is gone, and the reservation is kept.
- Runs already held have no record of what they left on the Mac, so asking Docker now would not be
  enough. Their own task continues as above, and a restart releases them: ASTRA starts every
  container with `--rm` and without a restart policy, so none comes back.
- Nothing asks Docker again later. A second question needs a background loop for a case that is
  already rare, and a person can still decide in `Review workspace`.

Validation: evidence tests for gone, a process left on the Mac, and no answer; a two-message container task in
the dev app on Claude, Codex and Copilot. This comes before PR 2: without it no container task can
continue, whatever image it uses.

### PR 2. Read the definition; build the right image at the right path

- A `ContainerDefinitionResolver` that applies the source order for the dev container (image and
  Dockerfile forms) and Dockerfile sources, and returns a resolved definition plus the left-out
  items with reasons. Dev container files are parsed with comments and trailing commas allowed and
  the standard variable substitutions.
- New optional fields on `WorkspaceExecutionEnvironment`: build target, build context, build
  arguments, named volumes, container variables, setup commands, left-out items. The definition
  fingerprint becomes a content hash of the definition file and the Dockerfile, replacing size and
  modification time.
- The build passes the stage, context and arguments, and tags the image with the fingerprint, so a
  changed definition is a new image and a pinned task keeps the one it ran with.
- The planner accepts the `devcontainer` kind and mounts the checkout at the resolved path.
- The prompt section names the real path.

Validation: resolver tests on F2, F3, F7, F8, F9, F14. Planner tests for the build request and the
mount, including F15. A decoding test: a July snapshot (`docker_image`, `/workspace`, no new
fields) plans exactly as before. Matrix rows F2, F3, F7, F8 (image and path only), F9. The matrix
is `Tests/ContainerProjectMatrixTests.swift`, run by `script/docker_project_definition_smoke.sh`.

Not covered by PR 2, and stated so the next increments pick it up:

- Named volumes are recorded and not mounted, and setup commands are recorded and not run. The
  prompt names both, so the agent does not take installed packages for granted. PR 3.
- The user a dev container names is recorded and not passed to Docker, so commands run as the
  image's own user. PR 3 owns the container and has to decide this together with who owns the
  files it writes.
- Dev container features are reported as left out; the tools they add are missing.
- `${containerEnv:NAME}` is replaced only for variables the definition itself sets. A value the
  image sets (`${containerEnv:PATH}:/more`) needs the running container: PR 3.
- An image a person names still mounts the checkout at `/workspace`.
- A setting that mounts a subfolder of the workspace somewhere else is reported, not applied.
- The fingerprint covers the definition file and the Dockerfile. A change only in a file the build
  copies, such as a lock file, is not noticed; `Build another image` rebuilds the same tag.

### PR 3. ASTRA owns the environment's lifetime

- A `WorkspaceContainerService` on the app side prepares the environment before launch, replacing
  the image preflight that only checks: build or pull if the fingerprint's image is missing, create
  named volumes, create or start the task's container, run the create command once, run the start
  command.
- State is read from Docker, not stored a second time: labels on a container carry the app channel,
  the checkout, the task and a digest of everything it was made from. The service answers "what
  state is this environment in" by inspection.
- The create commands run once in the task's own container, when it is made, as dev container
  tools do. The container then holds a file that says it was made and set up completely, also
  when there is no setup to run; one without it, as after a failed setup or a quit, is removed and
  made again. An earlier version of this PR ran setup in a
  container of its own and kept the result as an image that tasks shared. That saved a few seconds
  for a new task (5 s against 1 s on the reference project, with the packages already in the
  volumes), and it needed two promises that were hard to keep: that nothing of a task's ever
  reached the shared image, and that a second container's life was tracked as closely as the
  task's. 21 of that version's 30 review findings were about those two.
- The container is named for the task and for the copy of ASTRA that made it, because an imported
  workspace keeps its task IDs. A run whose digest is unchanged starts the same container. One
  whose plan changed (a read-only run, a new input folder) gets a new container on the same
  volumes, and setup runs in it again; what earlier runs installed into the volumes is still there.
- A run that may only read the checkout is not blocked when setup fails: the task says that setup
  could not run and goes on. A later run that may write gets another container, and the whole setup.
- Setup runs in the task's container, so it would have what the task has, a connected credential
  included. So beside a credential ASTRA does not run the project's setup or start commands at
  all: the task says so once, and the agent is given the setup commands to run when the work
  needs them. A project that needs no credential is set up as before. The one-time question per
  project (a separate PR, decided 2026-12-21) is what will let ASTRA run them for a project the
  person trusts.
- A start command that fails does not stop the run, as in the dev container tools. The task says so
  once for each command, whichever message it first fails on. On the reference project the start script ends in a command that needs an
  add-on ASTRA leaves out; stopping there would have stopped every message.
- Leaving these commands out is not a wall against a project that means harm: its own image
  decides which programs exist in the container, and the agent runs the project's commands as
  part of the work. Choosing Container for a project means trusting its code with what is
  connected to it.
- Known limit: setup is serialized per checkout within one running copy of ASTRA. Two copies on the
  same data folder (two development builds side by side) that prepare the same checkout at the
  same moment can install into its volumes at once. Releasing the checkout and recovering a
  cut-short preparation are coordinated across copies.
- Known limit: a container is named after its task's id. Importing the same workspace twice gives
  two tasks one id, and so one container. Deleting one of them leaves the container while the other
  is stored, and a checkout runs one writer at a time; two such tasks in different folders would
  still take turns replacing it.
- Known limit: preparation is not cut short by a run's time limit. A first build that outlasts the
  limit ends that run, and the next message finds the image built; cutting it short would start
  the build again every time.
- Known limit: a new volume is handed to the container's user at its top folder only, and dev
  container tools do not do that much. A project that changes its user after packages were
  installed has to change their owner in its setup.
- Known limit: after a quit in the middle of a run, a container on a Docker that is no longer the
  selected one keeps running until that Docker is selected again; the launch sweep stops it then.
- Known limit: what setup installs outside the volumes and the checkout is installed again for
  each new container. A project that installs a lot that way is better served by doing it in its
  Dockerfile, which Docker caches.
- `astra-workspace` stops creating and removing containers. It runs commands in the one the service
  prepared.
- When a definition names its own path for the checkout and ASTRA mounts it elsewhere, that path is
  replaced in the setup and start commands and in the variables as well as in the volumes. Text that
  only looks like it, inside a longer name or below another folder, stays.
- Project code can run in a container before any provider exists. The task's receipt names each such
  container and its Docker before that, and drops it when that Docker confirms that it is stopped
  or gone. Until then
  the checkout stays reserved, also after ASTRA quits. A pass at launch, and again while Docker does
  not answer, stops what is left and ends the hold; a restart of the Mac ends it too.
- A run's end stops the container. Removing it happens when the task is deleted or marked done, when
  the definition changes, and in a sweep at app launch for containers whose task is done or no
  longer exists. A run that waits for an approval counts as at work.
  The sweep touches only what carries the label of the same app channel and App Support folder.
- Named volumes belong to the checkout: the workspace's root checkout shares one set; a task
  worktree gets its own, so two branches with different lock files do not fight over one set of
  installed packages. The launch sweep removes the volumes of a checkout whose folder is gone, and
  never an image.
- Builds are serialized per tag. Making a container and setting it up is serialized per checkout,
  because the tasks of one checkout share its volumes.
- Preparation writes typed task events (building, setting up, ready, failed with the step's output)
  and the existing `executionEnvironmentChanged` audit records.

Validation:

- Service tests with a fake Docker runner: each state is derived from inspection results; build is
  skipped when the image exists; the create command runs once across two runs of a container and
  again after the fingerprint changes; a failed create command blocks the launch and leaves no
  container; a container whose setup was cut short is replaced; two tasks of one checkout set up
  one after the other.
- Sweep tests: a labelled container without a task is removed; an unlabelled container and a
  container of a live task are not.
- Tool tests: the tool never issues `run`, `stop` or `rm`.
- Matrix: F8 in full and F15, each as two consecutive tool sessions. A file written to a named
  volume in the first is present in the second, and setup runs once per container.
- By hand on the reference workspace in the dev app, two messages in one task:
  - Message 1: preparation events appear; the project's tools answer (`dbt --version`).
  - Message 2: the container is ready in a few seconds; `dbt deps` and `dbt parse` work with no
    edits to the repository.
  - Afterwards: the host's virtual environment still holds macOS binaries, `git status` is clean,
    and `docker ps -a` shows one stopped container for the task.
  - Deleting the task removes the container.
- Launch time of message 2 against today's per-run container, reported in the PR.

### PR 4. Container commands for every provider

- `astra-workspace` gains a command-line mode beside its MCP mode: `astra-workspace exec -- …` and
  `astra-workspace job start|status|tail|wait|cancel`, on the same executor, path mapping and
  host-command refusals. It is put on the provider's `PATH` the way `astra-host-control` is.
- The capability profile gains a workspace relay beside the host-control relay. A provider that
  takes MCP keeps MCP. One that does not (Antigravity, OpenCode, and Codex where the
  organization refuses MCP servers) gets the relay, and `missingDockerWorkspaceShell` no longer
  blocks it. Cursor does not get it yet: the relay answers only a helper started below the run's own
  provider, and where Cursor starts its commands could not be checked without a signed-in Cursor. A
  Cursor task in Container mode stays blocked, as before, and the task says so in one sentence.
- The prompt section states the one route the run has, as the host-control contract does.
- A relay run keeps the provider's own shell, because the relay is called through it. ASTRA cannot
  stop such a provider from running a project command on the host; it can say so and show it. The
  run is recorded with `shell_route=astra_workspace_cli_relay`, and a host shell command that names
  a tool the container provides is marked in the transcript.

How it works:

- A provider's own sandbox can refuse Docker, so the command does not call Docker itself. It leaves
  its request in a folder made for that run, and ASTRA runs it in the task's container with the
  tool's own executor. ASTRA answers only its own helper, started below that run's provider (a headless run of each
  relay provider showed its commands start directly below the process ASTRA launched), and closes the
  folder when the run ends. The request only says that a call waits: any process of the same user can
  rewrite a file in `/tmp`, so ASTRA reads the command from the helper's own arguments and current
  folder, as the kernel reports them, and answers each helper process once. Those commands run from ASTRA, not from the provider, so the container's
  stop first closes the relay and waits for a command still running. The container's settings never
  enter the provider's environment.
- Under a policy that asks, the inner command is judged, not the word `astra-workspace`. A call with
  anything beside it (`; curl …`) is judged as the host command it is, and so is a program of that
  name other than ASTRA's helper (`./astra-workspace`). A `job start` is recorded as the command it
  starts, never as its action, because its answer says only that the job started.
- The mark compares the programs of the run's host commands with what is on the container's `PATH`,
  read once before the provider starts. It leaves out programs every system has (`ls`, `cat`) and `git`,
  and it is one line for the run. If ASTRA restarts during the run, nothing is marked.
- A command's output keeps the first and last 128 KB of each stream, less when both streams are long
  so that the answer fits ASTRA's 1 MB message, and no more than 1 MB of each end is held while it
  runs. Input typed into the command is
  refused with a message, because the container would not get it.
- A Copilot too old for an extra MCP file has no route and is still blocked, with the reason.

A long preparation does not hold up other Antigravity tasks. An Antigravity run waits for a writer
that came before it, but it writes no shared launch state, so it holds no lease while its container
is built.

Validation: compatibility tests giving each known provider profile its route (MCP, relay, or
blocked with the reason), including Codex with MCP refused. Command-line parsing and output tests
with the same refusals as the MCP tool. The PR 3 matrix rows repeated through the command line. By
hand: one task per relay provider that is installed runs a fixture's command through the relay, and
a deliberate host call is marked.

### PR 5. One row in the Environment box

- `WorkspaceDockerViewModel` reads the service's state and exposes one row and at most one problem
  row. The picker offers Host and Container, and more entries only in the three ambiguous cases.
  Choosing Container starts preparation in the background, so the first task does not wait for the
  whole build.
- The Build, image, Detected, Provider, Workspace commands, Host capabilities and credential rows
  are removed; their facts move into the expanded row.
- A pinned task keeps its `Pinned to` row and its one action to move its next retry.

Validation: view-model tests for the row set of each state in "The Environment box after",
including zero Docker rows for a workspace that defines nothing and exactly one problem row per
problem. A rendered image of the box in each state, attached to the PR. By hand in the dev app with
F8: Host, Container, Building, Ready with no other input; quitting Docker shows `Start Docker`, and
the button recovers once Docker is back. The PR description counts rows, actions and decisions
before and after.

### PR 6. Compose

Built as planned. What the plan left open is decided here.

- The resolver reads a Compose project through `docker compose config --format json`, which applies
  the project's own interpolation, profiles, includes and `extends`. It needs the Compose plugin;
  without it the source is reported as unavailable with installing it as the fix, and a Dockerfile
  in the same folder is offered instead. Compose only reads here: it starts nothing and the daemon
  is not asked.
- Compose is asked twice. The first reading leaves the services' variable files closed
  (`--no-env-resolution`) and shows where they are. The second, which opens them, happens only when
  every variable file of the project is inside the workspace folder: Compose opens all of them or
  none. With one outside, each service keeps the variables written in the Compose file, and the
  row says the files were not read. A file inside the folder that Compose cannot open is the
  project's mistake: the source is reported as unusable, in Compose's words. Parts of a project that live in a
  Git repository or a registry are switched off for both readings, so reading a project never
  downloads anything.
- Compose fills `${NAME}` in a file from the environment it runs in, and what it fills in becomes a
  variable in a container. So Compose is shown where Docker is and the names a dev container file
  may copy from the Mac (PR 2), and nothing else. A name the file asks for beyond those is left
  empty and reported, unless the file gives a default or the project's own `.env` sets it. A
  `.env` that is a link to a file outside the workspace folder stops the reading.
- Compose follows `include` and `extends` before it answers, and what it reads there can become a
  variable in a container whose image the same file names. So Compose runs in a macOS sandbox
  (`ComposeReaderSandbox`) that can open the workspace folder and Docker's own programs and
  settings file, and nothing else. The limit is on the process and not on the file's text, which
  can spell a name in ways a search misses.
- The workspace service is chosen by rule. For a Compose file at the folder root it is the service
  that mounts the folder, or builds from inside it. The checkout goes where that service mounts
  the folder, or to `/workspace`. Two such services give two environments, each named after its
  service: that is the one choice the picker shows. A dev container definition names its service
  itself, and its `runServices` start as well. What that definition says about its container
  (`${containerWorkspaceFolder}`, `${containerEnv:NAME}`) means the service's checkout path and
  the service's variables.
- ASTRA starts the workspace service and the services it depends on as its own containers, on a
  network that belongs to the task. Each is reached by its service name. ASTRA does not hand the
  file to `docker compose up`, because that would apply whatever the file asks for. Services
  nothing depends on are not started.
- The boundary has two levels.
  - A service that asks for privileged mode, added capabilities, security options, host
    networking, a host namespace, devices or the Docker socket is not started. As a dependency it
    is left out and reported. As the workspace service it is not offered, and the row says which
    of these it asks for. `no-new-privileges` only takes away, so it is not counted as a
    security option here.
  - What only concerns reaching a container from the Mac is left out and the service still runs:
    published ports, mounts from outside the workspace, secrets and configs, another container's
    namespace or network, network aliases, and settings ASTRA does not apply. Each is reported.
- A dependency gets its image, its own command and entry point, its variables, user, working
  directory, health check (or none, when the file turns it off) and volumes, and nothing else. It never gets a folder of the Mac, so a
  file it mounts from the project is left out and reported, and it never gets a credential: a
  connected credential reaches the workspace service only. Its volumes belong to its container, so
  its data lasts as long as that container does. One that has to be built is left out and
  reported; only the workspace service's image is built.
- A dependency's own command is the image doing its job and always runs. The workspace service's
  command does not: ASTRA keeps that container waiting for the task's commands, and the row says
  so. Setup and start commands come only from a dev container definition, and beside a credential
  they are left out as in PR 3.
- Nothing is stored. A dependency's container is named after the task's container and its service,
  and carries the task's labels and a digest of what it was made from. It is reused when the digest
  matches, replaced when it does not, and removed when the project no longer asks for it. The
  network is found by its name; one of that name that ASTRA did not make is refused. The network
  is there only while the task's containers run: it is removed when a run ends and made again for
  the next message, because Docker has room for about thirty networks and a task that waits must
  not hold one. Docker knows a network by its ID, so the stopped containers are connected to the
  new one before they start. One that cannot be connected is made again. The task
  container's digest covers its network and its name on it, not the dependencies, so a changed
  database does not replace the workspace's container.
- Dependencies start in dependency order before the task's container. One that others wait for with
  `service_healthy` gets 90 seconds to call itself healthy. A dependency that cannot be made, stops
  at once or stays unhealthy is reported in the task, and the work goes on without it. One that
  nobody waits for is asked once, right after it starts, whether it still runs. A dependency of
  an earlier message is removed only when it no longer fits the project, or when Docker lost the
  network it was made on and cannot put it on the new one. It is never removed because Docker
  was slow to answer or could not start it: that is reported, and its data stays.
- Lifetime follows the task's container: stopped after it when a run ends, removed with it when
  the task is deleted or done, and swept at launch with the network. A creation that fails or is
  cancelled removes the containers and the network it made, and stops the dependencies it started
  again, in the same turn.
- The build is refused when any file of the definition changed since it was read, as for a
  Dockerfile. The files are compared by content, because reading a Compose file again takes the
  plugin. The image's name must be the one those files, the stage, the context and the build
  arguments give, so a saved environment cannot have the project's image built under the name of
  another image.

Limits:

- `service_completed_successfully` is not waited for.
- A health check is given to Docker as a shell line, because `docker create` takes no other form.
  A dependency whose image has no shell is then never healthy, and what waits for it is told so.
- `command: []` beside an image's own entry point cannot be said to `docker create`. The image's
  own command runs, and the row says so. Timing given for an image's own health check, with no
  check of the file's, is not passed on, and the row says so.
- A dev container whose `workspaceFolder` is made of a variable that only its Compose service
  sets is not offered: the folder is read before the service is.
- A network with the name ASTRA gives a task's network (the app and the task's ID are in it),
  which this copy of ASTRA did not make, is never used. It is still removed with the task once
  nothing runs on it.
- The build is checked against the Compose files, the Dockerfile, the stage, the context and the
  build arguments. A file that Compose includes is not compared: if it changes what is built, the
  project shows a new environment, and a task pinned to the old one keeps building the old one.
- Dev container features (PR 7) are not installed into a Compose service's image, also when the
  build tool is there. They are reported as left out.
- `network_mode: service:<name>` is not honoured. That service becomes a dependency reached by its
  name, not as localhost.
- A project that includes, extends or takes variables from a file outside the workspace folder is
  not offered, and the row says so. A Compose plugin that is not in Docker's
  app, `~/.docker/cli-plugins`, Homebrew or `/usr/local` may be reported as missing.
- Docker's settings file stays readable, because it says where plugins are. A project that names it
  as a variable file always fails, but Compose's error can quote its first line, which may hold a
  registry login, in the row on this Mac. No container gets it.
- Compose can also fill in where Docker is (`PATH`, `DOCKER_HOST`, `DOCKER_CONTEXT`,
  `DOCKER_CONFIG`). These are not secrets, and they are not reported.
- A task moved from a Compose environment to another kind keeps its stopped dependencies until
  it is deleted or done.
- A dependency that is unhealthy on every message makes each message wait the 90 seconds again.
- Only Compose's first standard file name in the folder is read, with its override beside it.
  `COMPOSE_FILE`, `COMPOSE_PROFILES` and the other Compose variables of the person's shell are not
  used.

Validation: resolver tests on recorded `docker compose config` output for F11, F12, F13 and for a
project whose services ask for privileged mode, host networking, added capabilities, security
options and the Docker socket (F11b). Tests of both readings and of the missing plugin. Service
tests with the fake Docker runner, on the exact commands: network creation, start order, reuse,
replacement, the network made again for the next message, a failed and a cancelled creation, the
health wait, and that a dependency gets no folder, credential or variable of the task. Teardown, deletion and sweep tests. Planner tests
that the privileged, host network, Docker socket and forbidden-mount refusals hold for a Compose
environment. Matrix rows F11 and F13 against real Docker: the app service reaches the database
service by name, the next message finds the same containers, and containers and network are gone
after the task is deleted.

### PR 7. Dev container features

- When a definition lists features and the dev container build tool (`devcontainer`, from
  `@devcontainers/cli`) is installed, ASTRA has it build the image, and then makes and starts the
  container itself, under the boundary, like any other. The tool only builds: ASTRA starts
  `devcontainer build`, never `up` or `exec`.
- When the tool is not installed, the features are left out and the report says so, with the
  install command as the fix. ASTRA does not download the tool on its own.
- The tool is looked for in the folders installs use (`~/.local/bin`, `/opt/homebrew/bin`,
  `/usr/local/bin`, `~/.npm-global/bin`, `~/.devcontainers/bin`) and then on the `PATH` of the
  person's login shell, so an app opened from the Dock finds what a terminal finds. A copy inside
  the workspace folder does not count: a project cannot supply the program ASTRA runs on the Mac.
  The task says which path builds.
- The tool runs on the Mac, so it is given as little as a build needs:
  - It reads a definition ASTRA writes into a folder of its own: the image or the Dockerfile build
    (stage, context, arguments), the features, and the users the definition names (`remoteUser`,
    `containerUser`), which a feature's install script sets its tools up for. Nothing else. The
    project's file is not handed over, so its commands meant for the Mac, its raw Docker options and its mounts never
    reach the tool.
  - Every path and name is an argument: ASTRA's folder, the definition in it, the image name, the
    Docker program, and a folder for the tool's own data.
  - It is started with a short list of the Mac's variables: where Docker and the person's Docker
    sign-ins are, and how to reach the network. A token in the person's shell is not among them.
  - A value of the Mac reaches a feature's options only by the rules PR 2 has for build arguments.
    A definition that would still hold `${…}` text for the tool to fill in is not handed over, and
    its features are reported as left out.
  - What the tool downloads goes into ASTRA's folder, which is removed after the build.
- Building with the tool downloads each feature's code from the registry the project names and
  runs it while the image is built, inside Docker. That is the trust a Dockerfile build already
  has: choosing Container for a project means trusting its code. The build is the same whatever is
  connected to the container, and is never given a credential.
- The image is found again from Docker by its name (`astra-<folder>:def-<digest>`), as a Dockerfile
  build is; nothing records built images, and the sweep still removes no image. The name covers the
  definition file, the Dockerfile, the image the features go on, the features with their options
  as written, the users they are installed for, the project's feature lock file, and that the
  features are in the image. So one definition has one image
  without the tool and another with it, and each is its own environment: installing the tool later
  gives a new container with the features, the way an edited definition does.
- The project's feature lock file (`devcontainer-lock.json`), when it is inside the workspace
  folder, pins the versions. The tool gets a copy, and the project's file is not written to.
- The build has the time limit of any image build and ends with its task when that is cancelled;
  the programs the tool started end with it. Docker names an image only once its build has
  finished, so a build that does not finish leaves no image under the name.
- After the build ASTRA reads what the image says about itself (the `devcontainer.metadata` label
  the tool writes). A feature that asks for privileged mode, added capabilities, security options
  or the Docker socket is installed and gets none of them, and the task says once which feature
  will not work fully and why. The same is said of a mount, a start script or a setup command that
  a feature brings: ASTRA makes the mounts and runs the commands the project's own definition
  names, and no others.

Not covered by PR 7:

- A feature that is a folder of the project (`./my-feature`) is left out and reported, because the
  tool reads ASTRA's definition and not the project's folder.
- Features in a private registry are found through the person's Docker sign-in (`docker login`). A
  token that is only in the shell (`GITHUB_TOKEN`) is not passed to the tool.
- The user that a feature or a base image suggests in its own metadata is not applied. The user the
  definition names is, as before.
- What a feature needs is known only once the image is built. It is said in the task, not in the
  Environment box before a first build, and the agent's instructions do not carry it.
- A task keeps the environment it is pinned to. After the tool is installed, the Environment box
  offers the container with its features as another environment, and a task is moved to it there.
- On a Docker without BuildKit the tool leaves one helper image of its own
  (`dev_container_feature_content_temp`), which ASTRA does not remove.
- A tool that is installed where only the person's shell `PATH` finds it (a Node version manager's
  folder) is found once ASTRA has read that `PATH`, a moment after it opens. Until then the
  Environment box can show the container without its features.

Validation: build-request tests for both cases through the fake runner: the exact command, the
variables and the definition the tool is given, and the report when it is missing. The same through
a real process that stands in for the tool. A test that the build is the same beside a connected
credential and names neither its folder nor its variables. A test that a feature asking for
privileged mode or the Docker socket gets an ordinary container and is reported, and that the
planner's refusals hold. Matrix row F10 with the tool installed and without.

A check for a real project, with the real tool: a definition whose features add a user and `sudo`,
and whose start command uses them, gets a container where the user exists, `sudo` is present and the
start command exits 0. Without the tool the same project reports the missing user and the failed
start command.

## Limits that hold for every project

- What needs privileged mode, host networking or the Docker socket does not run under ASTRA:
  Docker-in-Docker, local Kubernetes clusters, workers that launch containers.
- Only Google Application Default Credentials are connected into a container today. Other secrets
  a project needs inside the container (private package registries, cloud keys) are a separate
  piece of work. GitHub, Jira and the other connectors keep working through the host.
- Long-running managed jobs need `setsid` in the image, as today.
- A relay answer travels back as a file in `/tmp`. Another process of the same user can rewrite it,
  so it could show the agent output that its command did not print. That runs nothing in the
  container. Changing which command runs would need a debugger's access to the helper, which the
  hardened runtime refuses without root.
- Remote Docker (a TCP or SSH endpoint) stays refused. A remote daemon reached through a socket
  file that some other program forwards to this Mac looks local and is not refused; ASTRA cannot
  tell the two apart from the endpoint.

## Not in this plan

- **Provider inside the container.** See principle 1. The dormant planner path is left alone.
- **Attaching to a container the person started** (from an editor, for example). It gives the full
  environment, including what ASTRA refuses to create, by running commands in a container ASTRA
  did not make and cannot vouch for. That is a separate security decision and a separate spec.

## Decisions for the owner

1. **Setup commands run without a prompt.** They are the repository's own code, they run inside the
   container, and the agent could run the same commands itself. Choosing Container for a workspace
   is the consent, and a changed definition is shown as "rebuilding", not asked about.
   Recommendation: accept. The alternative is a confirmation the first time and on each change.
2. **Host stays the default.** A workspace with a definition offers Container but does not switch
   to it, so nobody meets a first build they did not ask for. Recommendation: accept.
3. **Credentials connect automatically, with no toggle.** Preflight already connects Google
   credentials when the project needs them and they exist. Removing the toggle makes that the only
   path; disconnecting stays in the expanded row. Recommendation: accept.
4. **The relay is guidance and a record, not a wall.** For providers without MCP the choice is this
   or no container support at all. Recommendation: accept, and say so in the expanded row for those
   providers.
