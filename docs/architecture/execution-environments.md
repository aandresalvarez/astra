# Execution Environments Architecture

Execution environments describe where provider reasoning runs, where project
commands run, and which paths or credentials are projected into each boundary.
They are task/run launch inputs, not view-local toggles.

## Owners

- `ExecutionEnvironment` owns the persisted environment contract and launch
  planning for host, Docker, and mixed host-provider/workspace-container modes.
- `ExecutionEnvironmentProviderPlacement` records whether the provider process
  runs on the host or inside the workspace executor.
- `Workspace` owns workspace defaults. `AgentTask` and run launch manifests own
  the effective snapshot used by a specific task.
- `ContainerDefinitionResolver` is the only reader of a project's container
  files. It turns a dev container definition or a Dockerfile into a
  `WorkspaceExecutionEnvironment`, with what it left out and why. Views, the
  build, the planner and the prompt read that value, never the files.
- `ContainerDefinitionMountLayout` decides which container path the checkout
  and the definition's folder take; `DockerExecutionPlanner.mountPlan` stays
  the one place mounts are made.
- `WorkspaceDockerViewModel` owns the UI editing flow for Docker settings and
  writes those settings back through the workspace model.

## Invariants

- Provider placement and workspace command placement are separate decisions.
  A host provider may still route project shell commands through the Docker
  workspace executor.
- Path mappings and mount plans must be computed before provider launch. Runtime
  adapters receive the resolved launch context rather than discovering Docker
  state on their own.
- Credential and host-control access stay on the ASTRA side of the boundary.
  Docker workspace shell commands use explicit MCP tools or connector
  projections instead of inheriting host secrets.
- UI settings are defaults. The launch preflight and runtime manifest are the
  audit trail for what a particular task actually used.
- Docker must live on this Mac, and which product provides it does not matter.
  `DockerContextProbe` asks the CLI for the endpoint in use (after
  `DOCKER_HOST` and `DOCKER_CONTEXT`) and accepts a local socket whatever the
  context is called; an endpoint on another machine is refused. The launch
  check hands that endpoint to the workspace tool as
  `ASTRA_WORKSPACE_DOCKER_HOST`, through
  `AgentRuntimeExecutionPolicy.localDockerEndpoint`, so the tool reaches the
  daemon that was checked even when the default socket path is someone else's.
  The tool uses only a local socket: an inherited or capability-supplied
  `DOCKER_HOST` for another machine is ignored.
- The workspace container starts the same way for any image
  (`DockerWorkspaceContainerStart`): the image's entry point is replaced by a
  shell, an init process owns PID 1, and the image's own `PATH` is kept behind
  ASTRA's project directories. The one thing an image must have is `sh`; a
  missing shell is reported in those words, when the image is named and when a
  command first needs the container.
- A workspace container lives as long as its run, with any job started in it.
  The tool stops it when its input closes, and ASTRA stops it by name once the
  provider has ended, because a provider may kill the tool before it can.
  Docker's answer is saved in the run's exit proof. With a clean process table
  on the Mac it ends the run's workspace reservation (`RuntimeReservationRelease`);
  without an answer, other tasks wait as for any run ASTRA lost track of.
- The source order for a project's own container is fixed: a usable dev
  container definition, then a `Dockerfile` or `Containerfile` at the folder's
  root. A dev container ASTRA cannot run is reported, and the Dockerfile is
  offered beside it.
- A project file never widens the boundary. Privileged mode, capabilities,
  security options, host networking, the Docker socket, folders outside the
  workspace, published ports and commands meant for the Mac are never passed to
  Docker; each is recorded in `leftOutItems` with its reason. The planner
  repeats its own refusals on the saved copy, because a snapshot can come from
  an imported workspace.
- `${localEnv:…}` copies only names that describe the person's session (home,
  user, language, time zone). Any other needs a default, or is left out.
- The fingerprint is a hash of the definition file and the Dockerfile. With the
  folder, stage, context and arguments it is in the image's tag
  (`astra-<folder>:def-<hash>`). A dev container's ID also covers the values its
  substitutions became, such as `${localEnv:USER}`. A changed definition is a new
  environment and a new image; a workspace or task that saved the earlier one
  keeps it until someone moves it. Files the build copies are not in the hash.
- The checkout is mounted where the project expects it: the path a dev
  container names, or `/workspaces/<folder>`; for a plain Dockerfile, the
  image's working directory when nothing is there
  (`DockerImageWorkspacePathService` asks the built image), else `/workspace`.
  A task's worktree takes that path in place of the checkout it came from. A
  worktree with submodules stays at its host path, which Git needs, and can also
  be read at the project's path. When the project names its own Mac path, Git's
  shared directory is there, so a worktree goes to `/mnt/astra/checkout`.
- The project's variables travel in `ASTRA_WORKSPACE_DOCKER_PROJECT_ENV`, apart
  from ASTRA's own. The tool gives them to the container by value, ASTRA's win,
  and they are never set on the tool's Docker client.
- Named volumes, setup commands and the container's user are read and saved but
  not applied yet. The prompt says which volumes and setup are missing.
- The definition fields on `WorkspaceExecutionEnvironment` are optional. An
  environment saved before them decodes, signs and plans as it did.
- An image a person names (`Run in a container…`) goes through
  `DockerImagePreparationService`: reference check, download when this Mac
  does not have it, shell check. Only then is it saved as the workspace's
  environment.

## Related Files

- `Astra/Services/Runtime/ExecutionEnvironment.swift`
- `ASTRACore/ExecutionEnvironmentDefinition.swift`
- `Astra/Services/Runtime/ContainerDefinitionResolver.swift`
- `Astra/Services/Runtime/DevContainerFile.swift`
- `Astra/Services/Runtime/DevContainerVariables.swift`
- `Astra/Services/Runtime/ContainerWorkspacePath.swift`
- `Astra/Services/Runtime/ContainerDefinitionMountLayout.swift`
- `Astra/Services/Runtime/DockerImageWorkspacePathService.swift`
- `Astra/Services/Runtime/DockerImageBuildService.swift`
- `Astra/Services/Runtime/DockerLocalContext.swift`
- `Astra/Services/Runtime/DockerImagePreparationService.swift`
- `Tools/WorkspaceToolSupport/DockerWorkspaceContainerStart.swift`
- `Astra/Services/Runtime/TaskLaunchResourceResolver.swift`
- `Astra/Services/Runtime/AgentRuntimeLaunchPreflight.swift`
- `Astra/Services/Runtime/AgentRuntimeProcessRunner.swift`
- `Astra/Models/Workspace.swift`
- `Astra/Models/AgentTask.swift`
- `Astra/Views/WorkspaceDockerViewModel.swift`
