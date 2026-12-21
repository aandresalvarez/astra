# Project container environments

Status: written 2026-12-18. PR 1 is built in the PR that adds this file, and PR 2 in the one after
it; the other increments are not. The four recommendations in "Decisions for the owner" are the basis for the work. Each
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

### PR 3b. Ask once before a project's code runs on its own or gets a credential

**For the owner to confirm.** Two things.

1. The standing rule is that Auto asks nothing and that credential boundaries are not prompts.
   This question is shown at every permission level, Auto included. The reasoning: the rule is
   about what the agent does in a run, and the person has already given that order. This is a
   different decision, about a project. Its image and its setup decide which programs exist in the
   container, nobody reviewed them, and with the credential connected one of them can read it and
   send it away. In Auto nobody else would make that decision, so the level cannot answer it. It
   is asked once per project and never per run, and it does not go through
   `ExternalActionPolicy`, so the level still decides everything the agent does. If the owner
   prefers that Auto goes on without asking, the change is one branch in the gate; the hole
   described in PR 3 then stays open for Auto tasks.
2. Since 2026-12-21 the same question also covers the project's setup commands (see "One
   question, two things" below). That makes it wider than first decided: a project with a dev
   container that has setup commands is asked once at its first use, also when it needs no
   credential.

Status: the credential half is built and tested on the branch. The setup half and the wording
below are designed here and are built on top of the simplified PR 3, once that has merged.

#### One question, two things

PR 3 now runs the project's setup commands inside the task's own container, the one that also
holds a connected credential. So two things happen without anyone asking, and both let project
code act for the person: setup commands run, and a credential is connected. One answer per project
covers both.

- The first time a task in container mode would run the project's setup or start commands, or
  would get the Google credential, the launch stops before the container is made and the task's
  decision card asks: **Trust this project in its container?** Two buttons: **Trust** and
  **Not now**.
- The card is one line, so the conversation carries the explanation, written by the run that
  stopped: "`<project folder>` runs its commands in a container the project defines. If you trust
  it, ASTRA runs the project's own setup commands when the container is made, and connects your
  Google credential when the project needs it. Any program in that container can read a connected
  credential. Trust is remembered for this project. Not now applies to this task only." For an
  image a person named, the text names the image instead of the project's definition. The card's
  details repeat the same text.
- When the container would get a folder from outside the project, the text lists it: "The
  container also gets these folders: ...". A workspace file that slipped in a folder is then in
  front of the person at the one moment they decide.
- The text names the credential even when the project does not need one today. One question then
  stays one question: a project trusted for its setup is not asked a second time on the day it
  starts to need Google Cloud.
- **Trust** is remembered for the project. The run starts again: setup runs, the credential is
  connected if the project needs it, and no later task of that project is asked. The conversation
  says so once.
- **Not now** starts the run again with a plain container: made from the project's image, with
  the project's checkout and the task's own folder and nothing else from the Mac. No credential,
  no credential variables, no setup commands, no start commands, no other workspace folder. The
  conversation says so once. The agent's instructions say that setup was not run and that the
  credential is not connected, that it may run the setup commands when the person asks for it,
  and that it reports what it could not check.
- **Not now holds for the task**, across its messages and retries. A new task of the project asks
  again. "Not now" is about the work at hand, and a task is that unit. Asking with every message
  would nag; never asking again would turn "not now" into "never", with the way back hidden in a
  detail row.
- A trusted project launches with no question. A project with nothing to gate (a plain image, no
  commands, no credential needed) is never asked. Host mode does not change: nothing is mounted
  there and nothing is asked.
- A project whose saved environment already carries the credential, connected before this change,
  is asked once on its next launch.
- A task nobody is watching waits for the answer, like any other question in a task.
- Building the project's image is not gated. A build sees the project's own files and nothing
  else: no credential, no other folder. PR 2 already refuses a build that is not the one the
  project's files ask for.

Where the gate sits, in PR 3's simplified shape (setup runs once in the task's own container when
`WorkspaceContainerService` makes it, and the plan's digest covers the mounts and the create
commands):

- The question is asked in the launch preflight, at the point where the credential would be added
  to the environment and before any container is made. Without an answer there is no container
  with a credential mount and no create command has run.
- "Not now" is one marker on the task's environment snapshot. With it,
  `WorkspaceContainerSpecification` gives no create and no start commands and the plan has no
  credential and no outside folder, so the service makes a plain container and has nothing to
  run. The marker is its own field, not `declinedCredentialIDs`: PR 5 uses that one for
  Disconnect, which must not switch a trusted project's setup off.
- After **Trust**, the plan has the credential and the commands. That is another digest than a
  plain container's, so a container made earlier without them is replaced, and setup runs once in
  the new one. The credential is visible to that setup, which is what the question says.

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

#### Settings that came from a workspace file

A saved environment is JSON in the workspace, and `Import Workspace` reads it from a file that
can travel with a repository. It can carry setup and start commands, mounts of any folder of the
Mac, and a credential. None of that is an answer, and one more rule keeps it from riding on an
answer the person gave to the real project:

- **Saved commands and saved mounts count only when the project's files say the same now.** At
  launch, the setup and start commands that run are the ones the project's own definition gives
  at that moment. Commands in a saved environment that the project's files do not give (an
  import's, or ones the project has since changed) are not run, and a saved mount that is neither
  the project's checkout, a folder of the workspace, nor something the definition asks for is left
  out. The task says so once, with the way to fix it: choose the environment again, which reads
  the project's files.
- So a hostile file cannot add a command or a folder to a project the person trusts, and there is
  no second question for it. For a project the person has not answered for, the one question
  stands in front of everything.
- A named image has no commands of its own. Commands saved beside a named image are never run.

Folders outside the imported root belong to `Import Workspace`, not to this question. The import
takes a file's `additionalPaths` as written, so a file can name a folder anywhere on the Mac, and
host mode hands those folders to the agent just as container mode mounts them. A container rule
alone does not close that. What this design does: an untrusted project's container never gets
them ("Not now" above), and the question lists them before the person trusts. What it leaves
open is open question 4. `Astra/Services/Persistence/` is a code-owner path and is not changed
here.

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
  gets. The built half uses `declinedCredentialIDs` for it; the setup half moves it to the marker
  described above. An imported snapshot can therefore only withhold.
- If the store cannot be read, the project counts as not trusted and the question is asked.
- A second check sits before anything is started from the launch plan, whichever side the
  provider runs on: a plan that mounts a credential, or would run a command, for a project without
  a record stops the launch. A launch with no task behind it is refused the same way. It should
  never fire; it is there so that a path around the preflight fails closed.
- A saved mount that reaches the Google credentials folder under another name (the folder, one
  inside it, or one that holds it) is asked about like the credential itself, and "Not now" takes
  it out of the task's environment.
- The question is about the environment the launch will really use. A request made before the
  person answered works on an older copy of the task; that copy is what is asked about, and after
  "Not now" it loses the credential before anything reads it.
- Yes is saved only for the question that was shown. If the task would now connect to another
  project or container than the card named, nothing is saved and the run that follows asks about
  that one.

#### Taking the answer back

- No new always-visible control. In the one row of PR 5, the expanded detail lists the connected
  credential with **Disconnect**. Disconnect forgets the answer for the project, and the next run
  that has something to gate asks again. Until PR 5, the box's existing `GCP credentials` row does
  the same when it disconnects.
- A trusted project that needs no credential has no Disconnect to press. PR 5's detail needs one
  quiet line for it ("Trusted to run its setup. Forget"). That is the only addition this asks of
  PR 5.
- Only the answer to the question grants. **Connect** in the detail row, and the box connecting on
  its own, write the environment and nothing else, so the next launch still asks once.
- Containers already running keep what they were made with until their run ends. The next run's
  container is made without the credential.

#### Known gaps in what is built

An independent review of the credential half found these. The first two are closed by the rule in
"Settings that came from a workspace file", which is not built yet.

- Saved setup commands ride on a project's answer. The answer covers the project and its image,
  not the commands a saved environment adds, so an imported environment that points at a trusted
  project can add a setup command. Since PR 3 runs setup in the task's own container, that
  command runs where the credential is. This is the gap that makes the setup half necessary, not
  optional.
- Saved mounts of other folders (anything but the Google credentials folder) are mounted without
  a question.
- After a normal Connect, the old Environment box has no direct way to forget: the credential is
  written to the task, and the box's row for that task only says it is connected. It works from
  the workspace-level row, in two clicks. PR 5's Disconnect in the expanded detail is the real
  way back and must call the service.

#### Not changed

- Start commands are still skipped beside a credential, also in a trusted project. Open question 2.

#### Validation

Built and tested (credential half): store tests (asked once and remembered; a record for another
image or another repository does not count; forgetting makes the next launch ask; an unreadable
record asks). Identity tests (root checkout, registered worktree, two forged `.git` pointers,
folder without Git). Preflight tests with a temporary store: the question stops the launch and
mounts nothing; the answer then launches with the mount; Not now gives a plan with no credential
mount, one notice and the prompt line, and does not ask again in that task; a saved environment
that already carries the credential, as an import would, still asks; files in the project and a
task history that says "connected" grant nothing; an environment that names a trusted project's
folder is still asked about for its own checkout; a trusted project launches with no question; a
saved mount of the credential folder is asked about; a launch that works on an older copy of the
task is asked about that copy; yes for a card that names another project saves nothing. A test of
the second check with a fake Docker, with and without a task behind the launch, for both
placements of the provider. The gate takes no permission level, so there is no
branch for Auto to test. The two real-Docker scripts still pass.

To add with the setup half: a project with setup commands and no credential need is asked; Not now
makes a container and runs no command, with one notice and the prompt line; a trusted project's
setup runs; saved commands that the project's files do not give are not run, in a trusted project
too; a saved mount of a folder outside the workspace is left out; "Not now" mounts the checkout
and the task folder only; a real-Docker row that shows no command ran in an untrusted container.

#### Open questions for the owner

1. Confirm that the question is shown in Auto, and that it also covers setup commands (see the
   top of this section).
2. Should a trusted project's start commands run? Today they are skipped beside a credential.
   Running them would restore services projects start that way; it would also run project code
   next to the credential before the agent does anything. Recommendation: keep them skipped until
   someone misses them.
3. Should "Not now" on a project the person never intends to trust stop asking in new tasks? A
   third answer ("Never for this project") would do it, at the cost of one more decision in the
   card. Recommendation: no, until the repeated question proves annoying in use.
4. `Import Workspace` takes folders outside the imported root as the file names them. The
   recommendation is to keep only folders inside the imported root and to show the others as a
   list the person adds by hand. That change is in `Astra/Services/Persistence/`, a code-owner
   path, and it affects host mode too, so it waits for the owner's go-ahead and is its own PR.

### PR 4. Container commands for every provider

- `astra-workspace` gains a command-line mode beside its MCP mode: `astra-workspace exec -- …` and
  `astra-workspace job start|status|tail|wait|cancel`, on the same executor, path mapping and
  host-command refusals. It is put on the provider's `PATH` the way `astra-host-control` is.
- The capability profile gains a workspace relay beside the host-control relay. A provider that
  takes MCP keeps MCP. One that does not (Antigravity, Cursor, OpenCode, and Codex where the
  organization refuses MCP servers) gets the relay, and `missingDockerWorkspaceShell` no longer
  blocks it.
- The prompt section states the one route the run has, as the host-control contract does.
- A relay run keeps the provider's own shell, because the relay is called through it. ASTRA cannot
  stop such a provider from running a project command on the host; it can say so and show it. The
  run is recorded with `shell_route=astra_workspace_cli_relay`, and a host shell command that names
  a tool the container provides is marked in the transcript.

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

- The resolver reads a Compose project through `docker compose config --format json`, which applies
  the project's own interpolation, profiles, includes and variable files. It needs the Compose
  plugin; without it the source is reported as unavailable with that fix.
- The workspace service is chosen by rule (order 2 above, or the service a dev container
  definition names). ASTRA starts that service and the services it depends on as its own
  containers on a network private to the task, each under the same boundary. ASTRA does not hand
  the file to `docker compose up`, because that would apply whatever the file asks for.
- A dependency that asks beyond the boundary is left out and reported. A workspace service that
  does is not offered as an environment, and the row says why.

Validation: resolver tests on recorded `docker compose config` output for F11, F12, F13 and for a
service that asks for privileged mode, host networking and the Docker socket. Service tests for
network and dependency start order and teardown. Matrix rows F11 and F13: the app service reaches
the database service by name, and both are gone after the task is deleted.

### PR 7. Dev container features

- When a definition lists features and the dev container build tool is installed, ASTRA builds the
  image with it and then runs the container itself, under the boundary. A feature that needs
  privileged mode or the Docker socket at run time is installed but will not work, and is reported.
- When the tool is not installed, features are reported as left out, with installing the tool as
  the fix. ASTRA does not download it on its own.

Validation: build-request tests for both cases. Matrix row F10 with the tool installed and without.

## Limits that hold for every project

- What needs privileged mode, host networking or the Docker socket does not run under ASTRA:
  Docker-in-Docker, local Kubernetes clusters, workers that launch containers.
- Only Google Application Default Credentials are connected into a container today. Other secrets
  a project needs inside the container (private package registries, cloud keys) are a separate
  piece of work. GitHub, Jira and the other connectors keep working through the host.
- Long-running managed jobs need `setsid` in the image, as today.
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
