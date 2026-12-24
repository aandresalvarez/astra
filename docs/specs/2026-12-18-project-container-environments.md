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
- Credentials the project needs are connected when they exist on the Mac, once the person has said
  yes for that project (PR 3b). Launch preflight does the connecting, as it already does for Google
  credentials.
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
  copies, such as a lock file, is not noticed; `Rebuild`, beside the
  image in the expanded row (PR 5), builds the same tag again.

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

### PR 3b. Ask once per project before a credential is connected to its container

**Confirmed by the owner on 2026-12-22: the question is shown in Auto too.** The standing rule is
that Auto asks nothing and that credential boundaries are not prompts. This question is the one
exception, and it is shown at every permission level. The reasoning: the rule is about what the
agent does in a run, and the person has already given that order. This is a different decision,
about a project. Its image and its commands decide which programs exist in the container, nobody
reviewed them, and with the credential connected one of them can read it and send it away. In
Auto nobody else would make that decision, so the level cannot answer it. It is asked once per
project and never per run, and it does not go through `ExternalActionPolicy`, so the level still
decides everything the agent does.

**What this PR turns on.** By the owner's decision of 2026-12-21, PR 3 runs none of the project's
setup or start commands beside a connected credential. So until this PR, a project that needs
Google Cloud and has setup commands (dbt with BigQuery, for example) is not set up automatically:
the agent is told the commands and runs them when asked. The answer to this question is what
turns them on. This PR is therefore a visible function, not only a safeguard.

Status: built on top of the merged PR 3, except the rule for saved mounts, which is designed here
and left for a change of its own (see "Settings that came from a workspace file").

PR 3 says that choosing Container for a project means trusting its code with what is connected to
its container. This question is where the person decides whether a credential is connected at
all.

#### One question, one answer

- The first time a task in container mode would get the person's Google credential, the launch
  stops before a container is made and the task's decision card asks: **Connect your Google
  credential to this project's container?** Two buttons: **Connect** and **Not now**.
- The card is one line, so the conversation carries the explanation, written by the run that
  stopped: "`<project folder>` runs its commands in a container the project defines. With your
  Google credential connected, any program in that container can read it, including code the
  project brings with it. ASTRA then also runs the project's own setup and start commands in that
  container. Connect is remembered for this project. Not now applies to this task only." For an
  image a person named, the text names the image instead. The sentence about commands is there
  only when the project's files give commands. The card's details repeat the text.
- Nothing failed, so nothing says it did. The run that stopped reads **Paused for your answer**,
  and its recorded error is not drawn as a red "Run stopped" block: the conversation already
  carries the question. The second check's refusal keeps its own stop reason
  (`container_credential_refused`) and is still shown as an error.
- When the container would also get a folder from outside the project, the text lists it: "The
  container also gets these folders: ...". A folder a workspace file slipped in is then in front
  of the person at the moment they decide about the credential.
- **Connect** is remembered for the project. The run starts again with the credential, and the
  project's setup and start commands run beside it. No later task of that project is asked. The
  conversation says so once.
- **Not now** starts the run again with no credential in its container: no mount, no variables. The
  project's commands run as they do for any project that has no credential, because nothing of
  the person's is beside them. The conversation says so once, and the agent's instructions say
  that the credential is not connected and that it reports what it could not check.
- **Not now holds for the task**, across its messages and retries. A new task of the project asks
  again. "Not now" is about the work at hand, and a task is that unit. Asking with every message
  would nag; never asking again would turn "not now" into "never", with the way back hidden in a
  detail row.
- One answer, not two. There is no "connect the credential but do not run the project's commands".
  A program the agent runs for the task (the project's own tools) reads the credential just as a
  setup command would, so the second switch would be a decision with no protection behind it.
- A trusted project launches with no question. A project that needs no credential is never asked,
  and PR 3 runs its commands as before. Host mode does not change: nothing is mounted there and
  nothing is asked.
- A project whose saved environment already carries the credential, connected before this change,
  is asked once on its next launch.
- A task nobody is watching waits for the answer, like any other question in a task.
- Building the project's image is not gated. A build sees the project's own files and nothing
  else: no credential, no other folder. PR 2 already refuses a build that is not the one the
  project's files ask for.

#### How the answer reaches the container

PR 3 gives the shape: setup runs once in the task's own container when `WorkspaceContainerService`
makes it, every container is marked ready (`/.astra-setup-done`) whether or not setup ran, and
`WorkspaceContainerSpecification.leavesOutProjectCommands` is true for an environment with a
credential and any command.

- The question is asked in the launch preflight, at the point where the credential would be added
  to the environment and before any container is made. Without an answer there is no container
  with a credential mount.
- PR 3's rule stays as the fallback and gets one exception. The project's commands run beside a
  credential only when the store holds the project's answer and the commands are the ones the
  project's files give now (see "Settings that came from a workspace file"):
  `ContainerCredentialLaunchGate.runsProjectCommands`. The runner asks it through the run's owner
  on the main actor and hands the result to the specification as a value
  (`runsProjectCommandsBesideCredential`), never through the environment, which a workspace file
  can write. With no task behind the launch, or no record, the result is "leave them out".
- One value, three readers: the service that runs the commands, the plan's digest, and the
  agent's instructions (which must not say "setup was not run" for a trusted project). The owner
  decides it once per launch, from the launch's own checkout and mounts, and the worker adds the
  sentence to the prompt after that. A prompt built earlier, from the task alone, does not say it.
- **The digest must carry the answer.** A container made under PR 3's rule has the credential,
  was marked ready without setup, and has the same mounts and commands as the trusted plan. With
  the same digest it would be reused and setup would never run. So a mark is added to the plan's
  digest when the project's commands run beside a credential. The earlier container then has
  another digest and is replaced, and setup runs once in the new one. Containers of projects
  without a credential keep their digest and are not replaced by this change.
- "Not now" is `declinedCredentialIDs` on the task's environment snapshot, as built. It is
  written with `decline(_:onlyIn:)`; PR 5 uses it for
  Disconnect without naming a task, so that no goes wherever the environment is copied. For the
  task itself both mean the same: its container gets no credential. Without the mount the plan has another digest, so the container is made anew and
  its setup runs without the credential.
- The second check (below) still refuses a plan that carries a credential for a project without a
  record, so "credential connected, project not trusted" is not a state a container is made in.
  PR 3's rule covers it all the same, in case a path gets around both.

#### What "project" means

- The repository, by the path of its shared Git directory on this Mac. Every worktree of one
  repository is the same project, so a task in its own worktree is not asked again. A folder
  without Git is itself the project.
- PR 3 names volumes and labels by checkout path, because two branches must not share installed
  packages. Trust is about whose code runs, and all worktrees of a repository run that
  repository's code, so the identity here is wider.
- The identity is never read from the checkout's own `.git` pointer alone. A linked worktree,
  ASTRA's own task worktrees included, counts as its repository only when that repository lists
  the folder in its own registry and the two point at each other. Otherwise a project could write
  a `.git` file that points at a trusted repository and inherit its answer.
- The project is always the checkout the task works in, never the folder a saved environment
  names. An imported environment could name a project the person already said yes to.
- The answer also covers where the container's programs come from: the project's own definition
  (the files of that same project still ask for exactly that build), or one named image. The same
  folder with another named image is asked again. Without this, an imported workspace that points
  at a trusted folder and names its own image would get the credential unasked.
- Not the remote URL, which project code can rewrite, and not the workspace's ID, which an
  imported workspace keeps.
- Known limit: a different repository cloned later at the same path inherits the answer.
- Known limit: trust follows the project, not one version of its files. A trusted project that
  changes its setup commands in a later commit runs the new ones unasked.
- Known limit, by the owner's decision: for a named image the yes is kept by the image's name. If
  someone replaces an approved image under the same name, the new one gets the credential without a
  question. ASTRA downloads a named image only when it is missing; otherwise the image changes when
  someone pulls or rebuilds it.

#### What "Not now" covers

"Not now" covers every path by which the task's container could get the credential: the connected
credential, any mount that shows its folder, and the checkout itself. It does not cover the folders
the agent can read on the Mac, which come from the workspace's own folders and are the same with or
without a container.

Known limit: a Google credentials folder that does not exist when a run starts cannot be asked
about. If the person signs in to Google Cloud while a container that has `~/.config` is running,
that run can read the new credential. The next run asks.

The answer itself is kept out of a container's reach. No container starts, with or without a
credential, while it could write to the folder that keeps the answers, to one that holds that
folder, or to one that holds ASTRA's database: a program that can write there can write its own yes
(`ContainerCredentialLaunchGate.writableAnswersFolder`, checked on the final mounts). Other folders
an imported workspace can bring are the change of their own named below.

#### Settings that came from a workspace file

A saved environment is JSON in the workspace, and `Import Workspace` reads it from a file that
can travel with a repository. It can carry setup and start commands, mounts of any folder of the
Mac, and a credential. None of that is an answer, and one rule keeps a saved command from riding
on an answer the person gave to the real project:

- **Beside a credential, saved commands count only when the project's files say the same now.**
  The commands that run beside a credential are the ones the project's own definition gives at
  that moment, for the image the environment carries
  (`ContainerCredentialSubject.commandsAreTheProjects`). Commands in a saved environment that
  the project's files do not give (an import's, or ones the project has since changed) are left
  out by PR 3's rule. The task says so once, with the reason and the way to fix it: move the task
  to the project's current container in the Environment box. The agent is given the commands, as
  in PR 3. The project's files are those of the folder the definition was read from: a task in
  another worktree of the project can run the setup that folder gives, because the yes covers the
  project and not one version of its files. A named image has no commands of its own, so commands saved beside a named image never
  run beside a credential.
- So a hostile file cannot add a command beside the credential of a project the person trusts,
  and there is no second question for it. A credential the file carries is asked about like any
  other.

What this does not close: folders a workspace file brings. A saved environment can carry a mount
of any folder, and the import takes a file's `additionalPaths` as written, so a file can name a
folder anywhere on the Mac. Host mode hands those folders to the agent just as container mode
mounts them, and a project without a credential runs its commands beside them without a
question. A rule about credentials does not close that; it is about what `Import Workspace`
accepts. What this PR does is list every folder from outside the project in the question, when
there is one. The designed rule for the rest (a saved mount counts only when it is the project's
checkout, a folder of the workspace, or something the definition asks for; the import keeps only
folders inside the imported root) was approved on 2026-12-22 as a change of its own: it touches the
mount planner, which keeps saved mounts on purpose for worktrees and nested repositories, and
`Astra/Services/Persistence/`, a code-owner path.

#### Where the answer lives

- In a folder of ASTRA's own Application Support (`ContainerCredentialTrust`), one small file per
  project, container source and credential, written only by `ContainerCredentialTrustService`. It
  follows `TaskWorktreeOwnershipStore`: app-owned state that an import must not be able to carry.
  It is not in the project's folders, not in a workspace file, and not in anything `Import
  Workspace` reads, so a repository or an imported workspace cannot grant itself trust. No
  SwiftData model and no schema change.
- A credential or a command already written into a saved environment (by an imported workspace
  file, by an older build, or by the box) is not trust. The launch reads the store, and without a
  record it asks first.
- Every change is a typed task event (`container.credential_trust`) on the task where it
  happened and an `execution_environment.changed` audit record. The events are the visible
  record; only the store is authority. An imported event grants nothing.
- "Not now" is kept on the task's environment snapshot, the owner of what that task's container
  gets. An imported snapshot can therefore only withhold. It names the task it was said in
  (`credentialsDeclinedInTask`): a chained, corrective or forked task starts from a copy of that
  snapshot, and there the answer does not count, so a project that needs Google Cloud asks again.
  The copy does not carry the credential itself. Where ASTRA finds no need for Google Cloud in
  the project, the person connects it in the new task by hand.
- The task's "Not now" comes before the project's yes: when the checkout itself holds the credential
  and another task connects the project, this task still gets no container.
- A "Not now" whose checkout holds the credential stops the run in the preflight, before the task is
  isolated. A copy of that checkout would hold the credential in a folder nothing recognizes.
- A task moved to another container from the Container panel keeps its "Not now"
  (`WorkspaceExecutionEnvironment.keepDeclines(of:for:)`); connecting the credential there by hand
  takes it back. The same for an image the person names there, and for a task moved back to Drafts.
- The project's yes is read again right before the container is started or made. A build can take
  minutes, and the person can take the yes back in them.
- One function decides whether a task said "Not now": `WorkspaceExecutionEnvironment.declines(_:for:)`.
  It needs the task's id, and the two saved fields behind it are private, so no launch, retry,
  chained, corrective or forked task can read the answer without saying whose it is.
- The question looks at everything the launch would mount, also what one message attached and what
  the person let the run read. An input that "Not now" keeps out is in no mount, so the launch does
  not ask the container to protect it.
- The project's commands run beside a credential only with the variables and volumes the project's
  files give. A variable such as `BASH_ENV`, added by a workspace file, would make an unchanged
  command run something else.
- The last check and the commands use the checkout the launch was admitted with, not the one the
  task may have moved to while it waited.
- If the store cannot be read, the project counts as not trusted and the question is asked.
- A second check sits before anything is started from the launch plan, whichever side the
  provider runs on: a plan that holds the credential, connected or through any mount, for a
  project without a record stops the launch. A launch with no task behind it is refused the same
  way. It is there so that a path around the preflight fails closed.
- A mount that reaches the Google credentials folder under another name (the folder, one inside
  it, or one that holds it) is asked about like the credential itself, whether the environment
  saved it or the launch plans it from the workspace's folders. The question names a folder that
  shows more than the credential. "Not now" keeps every such mount out of the container; the
  mount planner does it, since a workspace's folders are planned on every launch. The checkout
  itself cannot be left out, so when it holds the credential the second check stops the launch
  and says so. The project's commands count such a mount as a credential beside them.
- An imported environment can connect a Google credentials folder that is not this Mac user's own.
  It counts as the credential too, the question names it, and the environment remembers it after
  "Not now", so that no other mount shows it (`ContainerCredentialLaunchGate.googleFolders`).
- The question is about the environment the launch will really use. A request made before the
  person answered works on an older copy of the task; that copy is what is asked about, and after
  "Not now" it loses the credential before anything reads it.
- Yes is saved only for the question that was shown. If the task would now connect to another
  project or container than the card named, nothing is saved and the run that follows asks about
  that one.

#### Taking the answer back

- No new always-visible control. In the one row of PR 5, the expanded detail lists the connected
  credential with **Disconnect**. Disconnect forgets the answer for the project, and the container
  it was pressed for does without the credential: that task's, or the one new tasks of the
  workspace get. Those runs do not ask. Any other run that would connect the credential asks again.
- The detail has three states: `Connected` once the project has its yes, `Asks first` while a run
  would ask, and `Not connected` after a no. Nothing is connected by choosing a container.
- Only the answer to the question grants. **Connect** in the detail row takes back a no and writes
  the environment and nothing else, so the next launch still asks once.
- Containers already running keep what they were made with until their run ends. The next run's
  container is made without the credential.

#### Known gaps in what is built

An independent review of the first part found these, besides what was fixed.

- Closed since: saved setup commands rode on a project's answer. The rule in "Settings that came
  from a workspace file" leaves them out.
- Saved mounts of other folders (anything but the Google credentials folder) are mounted without
  a question. They are listed in the question when there is one. Closed by the approved
  change to imported folders, which is not built yet.
- Closed by PR 5: after a yes the workspace's own row now shows `Connected` with Disconnect, also
  when the credential is written only to a task.

#### Validation

Built and tested: store tests (asked once and remembered; a record for another image or another
repository does not count; forgetting makes the next launch ask; an unreadable record asks).
Identity tests (root checkout, registered worktree, two forged `.git` pointers, folder without
Git). Preflight tests with a temporary store: the question stops the launch and mounts nothing;
the answer then launches with the mount; Not now gives a plan with no credential mount, one
notice and the prompt line, and does not ask again in that task; a saved environment that already
carries the credential, as an import would, still asks; files in the project and a task history
that says "connected" grant nothing; an environment that names a trusted project's folder is
still asked about for its own checkout; a trusted project launches with no question; a saved
mount of the credential folder is asked about; a launch that works on an older copy of the task
is asked about that copy; yes for a card that names another project saves nothing. A test of the
second check with a fake Docker, with and without a task behind the launch, for both placements
of the provider. The gate takes no permission level, so there is no branch for Auto to test. The
two real-Docker scripts still pass.

For the commands: beside a credential they run only after yes, not without a credential in the
plan (nothing is left out there), and not with no store to ask; the agent's instructions say
"runs" for a trusted project and give the commands otherwise; a command a workspace file added to
a trusted project's environment is left out; commands beside a named image are left out; commands
the project has since changed are left out. A service test: a container made with the credential
and marked ready without setup is replaced once the specification carries the yes, setup runs
once, the next start runs only the start command, and a plan without a credential keeps its
digest. The same through the runner with a run's owner and the store. The question's text says
that yes also runs the commands and lists a folder of the workspace from outside the project; a
named image with neither gets neither sentence.

#### Answered by the owner

- 2026-12-21: a trusted project's start commands run, together with its setup commands. Without
  the answer PR 3 runs neither beside a credential.
- 2026-12-22: the question is shown in Auto (see the top of this section).
- 2026-12-22: no third answer ("Never for this project") for now. "Not now" keeps applying to one
  task, and a new task asks again. To look at again if the repeated question proves annoying.
- 2026-12-22: a workspace file may not bring folders unseen. `Import Workspace` keeps only folders
  inside the imported root and shows the others as a list the person adds by hand, and a saved
  mount counts only when ASTRA would plan it itself. Approved as its own PR, because it changes
  `Astra/Services/Persistence/` (a code-owner path) and the mount planner, and affects host mode
  too. Not built yet.
- 2026-12-22: once is enough for a named image. The yes is kept by the image's name, and ASTRA does
  not ask again when the image behind that name changes (see the known limit above).
- 2026-12-22: two choices made here stand. This PR lists saved mounts from outside the project in
  the question and does not filter them. A task that started before its project changed its setup
  commands runs none of them beside a credential until it is moved to the project's current
  container.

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

How it was built, where the text above left room:

- The state a row shows comes from Docker each time it is asked. What runs ahead of a task is the
  image only, built or downloaded: it runs no project code in the project's folder, so it needs no
  place in the task queue. The project's setup runs in each task's own container, and the task
  says so (PR 3b decides whether it runs beside a credential). The box claims nothing about setup.
- The images of a Compose project's other services are not fetched ahead: the first task that
  needs them downloads them and shows it.
- A container that is chosen for a task that already ran is prepared then. Looking at such a task
  prepares nothing.
- A plain Dockerfile's folder is known only when its image exists. A task sent before that used to
  need the box to build first; now its launch asks the image before it makes the mounts.
- An image is ready when Docker has the one that was checked. A tag given to another image is
  checked again, and a plain Dockerfile's folder is asked again, also by the next launch.
- `Rebuild` is in the expanded row only, for a container that is ready and that the project's
  files define. It is for changes ASTRA cannot see, such as a lock file the build copies.
- A change in the project's container files is followed by one service, which saves it, audits it
  and writes it to a draft's history.
- The box remembers one container while Host is selected. A definition's earlier version is listed
  only on a task that is pinned to it.
- `Retry` is also the fix when Docker is not installed or is on another computer: ASTRA cannot do
  either for the person, so the row says what is wrong and looks again.
- Compose files and definitions ASTRA cannot run give the row with Host alone, and the reason
  inside it. One it can run is `Container` like any other, with its services in the expanded row.

The box in each state, as the app draws it (names are made up):
[light](images/2026-12-18-environment-box-light.png), [dark](images/2026-12-18-environment-box-dark.png). They were
drawn before `Rebuild` was added at the end of the image's line, where it looks like `Disconnect`.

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
  so. Setup and start commands come only from a dev container definition.
- The person's answer about a credential (PR 3b) decides for a Compose project as for any other.
  Its own container is made in the same place, after the same checks: "Not now" keeps the
  credential out, a container that could write where the answers are kept is refused before
  anything is made, and the yes is read again right before the container is made or, once its
  dependencies are up, started again. The dependencies are made by code of their own that has no
  credential and no folder to give, so a yes changes nothing for them.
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
- A Compose project's setup and start commands do not run beside a connected credential, also after
  "Connect". ASTRA runs them there only when the project's files give the same commands now, and
  reading a Compose project again takes Docker. The question does not offer it, and the task and
  the agent are told which commands were left out.
- A variable a service passes through by name (`- API_KEY`) gets no value from the Mac and is
  reported. As with Compose, a value the image sets under that name is taken away, unless ASTRA
  gives the container that variable itself. Names Docker's own client reads (`DOCKER_…`, `PATH`,
  `HOME`, `TMPDIR`, `SSH_AUTH_SOCK`) are the exception: Docker is not told of them, so
  the client keeps its value, the container never gets it, and a value of the image stays.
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
environment. Launch tests of the credential
rules above, with a yes taken back while the dependencies start. Matrix rows F11 and F13 against real Docker: the app service reaches the database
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
- With that credential connected, the container shell runs the project's `gcloud` and `bq`
  commands. Every program in the container can read the credential, so refusing two tool names
  would stop the project's commands and protect nothing. Without it they are refused with a
  message, like `gh`, `jira` and `ssh`, whose sign-in stays on the Mac. A task whose person said
  "Not now" counts as without it, whatever its environment carries. In the container ASTRA does not
  sort Google Cloud commands into reading and changing ones; the host Google Cloud tool still allows
  only read-only checks.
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
   Changed on 2026-12-21: there is still no toggle, and ASTRA asks once per project before the
   first connection. See PR 3b.
4. **The relay is guidance and a record, not a wall.** For providers without MCP the choice is this
   or no container support at all. Recommendation: accept, and say so in the expanded row for those
   providers.
