# Compose compatibility

The [OCI Image v1.1.1](https://github.com/opencontainers/image-spec/tree/v1.1.1), [Distribution v1.1.1](https://github.com/opencontainers/distribution-spec/tree/v1.1.1), and [Runtime v1.3.0](https://github.com/opencontainers/runtime-spec/tree/v1.3.0) specifications govern image, registry, and guest runtime behavior.
Compose Specification interoperability and Docker CLI compatibility apply where they preserve OCI semantics.
The [OCI verification matrix](https://github.com/container-plugin/coordination/issues/1) links product checks and open limitations.

The reference CLI is built from the Docker Compose checkout selected by [ComposeCompare](../Sources/ComposeCompare/main.swift).
The runtime adapter targets [Apple Container 1.8.0](https://github.com/apple/container/tree/1.8.0).
The [configuration comparison](verification.md#compare-with-docker-compose) checks parsed YAML and JSON, service hashes, and exit status for specific inputs.
The plugin uses Apple's Swift client for settings that the CLI cannot express and checks the selected runtime before launch.

## Commands

Run `container compose COMMAND --help` for the flags the parser recognizes.
Some recognized flags return an error when the runtime cannot honor them.

| Command | Behavior on Apple Container |
| --- | --- |
| `config`, `convert` | Validate and render YAML or JSON, list resources, show variables, or write output to a file |
| `version` | Print the plugin version with `--short`, `-f pretty` or `-f json` |
| `build` | Build local, HTTP, Git, or stdin contexts with Apple's builder, or select a named Buildx builder |
| `bridge` | Run conversion images, list local transformations, or extract a template project with Apple's builder |
| `pull`, `push` | Pull service images through Apple Container and push buildable service images through the Swift OCI client |
| `publish` | Push Compose source layers to an OCI registry, with optional environment files, image digests and application images |
| `create`, `up` | Select dependencies, check resource conflicts, prepare images, reconcile replicas and register project schedules |
| `scale` | Reconcile `SERVICE=COUNT` overrides, including zero |
| `start`, `stop`, `restart`, `kill` | Act on existing containers in dependency order or reverse order as appropriate |
| `pause`, `unpause` | Suspend and resume processes in running service replicas on supported Linux guests |
| `down` | Remove selected services or the project, with optional orphan, volume, and image cleanup |
| `rm` | Remove stopped service containers, with optional stop, confirmation bypass, and anonymous volume removal |
| `run` | Create a one-off container for a service or a manually triggered job |
| `exec` | Run a guest command with replica, environment, user, work directory, detach, and terminal options |
| `ps`, `ls`, `images`, `volumes` | List containers, projects, service images, and project volumes in table, JSON, or quiet form |
| `port` | List mappings or find one published TCP or UDP endpoint by replica |
| `logs` | Read or follow selected replicas, show timestamps, and filter managed logs by time |
| `attach` | Follow one replica, relay signals, and send input to a managed start with `stdin_open` |
| `events` | Show observed container and health changes as text or newline-delimited JSON, with optional time bounds |
| `stats` | Sample resource usage by container or sum it by project |
| `top` | List processes as the service user with the guest's `ps` or [BusyBox](#list-guest-processes) |
| `wait` | Wait for containers to stop, with optional `--down-project` teardown |
| `cp` | Copy files or tar streams to and from replicas, including [supported paths on stopped guests](#copy-files-and-tar-streams) |
| `commit`, `export` | Create an image from a service replica or export its filesystem |
| `watch`, `up --watch` | Apply local `develop.watch` rules to selected services |

Use `--progress json` for newline-delimited Compose progress and diagnostics on stderr.
The other progress modes are `auto`, `plain`, `tty`, and `quiet`. The alias `none` selects `quiet`.
The flag overrides `COMPOSE_PROGRESS` in the shell.
A value in a dotenv file participates in interpolation but does not select the progress mode.
Use `--progress quiet` to hide progress while keeping guest output from attached services.
For interactive `run` and `exec`, Compose preserves guest terminal control sequences and line endings.
Use `-T` to keep stdout and stderr separate.

The foreground `up` menu requires terminal input and output and a progress mode that renders a terminal display.
The menu is unavailable with `--wait`.
Press `d` to detach and leave the services running, `q` to stop the selected services, or `h` for help.
Press `w` to toggle watch, including when `--exit-code-from` or an abort flag monitors service exits.
After a planned watch restart, Compose monitors the replacement's exit.
Use `--menu=false` or `COMPOSE_MENU=false` to disable the menu.
Use `--menu=true` to override `COMPOSE_MENU=false` when the terminal and progress settings allow the menu.
Ctrl+Z suspends the foreground command and restores the terminal.
Resume it with `fg` to use the menu again.
Ctrl+C starts a graceful shutdown and a second Ctrl+C forces shutdown.
Set `COMPOSE_STATUS_STDOUT=true` in the shell to send empty `kill` and `rm` notices and TTY shutdown notices to stdout.
Resource progress uses stderr.
Use `pull --quiet` or `push --quiet` to hide layer progress while retaining image results.
Use the global option `--progress quiet` to hide resource progress too.
The plugin reports the image tag for a build and the reason for a skipped transfer when available.
Use `--parallel N` or `COMPOSE_PARALLEL_LIMIT=N` to limit concurrent operations on independent services.
The limit applies to image transfers, builds, startup, stops, kills, and removals.
It also applies when a file change triggers a restart or rebuild and when foreground `up` stops the project.
The flag takes precedence.
A value of `1` runs work serially, and nonpositive values allow unlimited concurrency.
The plugin orders dependent services and preserves serial dry-run output.
For independent Buildx targets, the plugin passes the limit to `buildx bake --jobs` on Buildx 0.38 or later.
It warns when a linked target or an older Buildx version prevents it from applying the limit.

## Experimental commands

The pinned Docker Compose CLI hides `alpha` in the top-level help.
Run `container compose alpha --help` to list the experimental commands.

`container compose alpha viz` writes a Graphviz DOT graph of the active services and their dependencies.
Use `--image`, `--networks`, and `--ports` to include image names, network keys, and published port mappings.
`--spaces` switches indentation from tabs to spaces. Set the width with `--indentation-size`.

`container compose alpha generate ID...` reads running or stopped Apple containers and writes a Compose model to standard output.
Use exact Apple container IDs. Each matching container counts once, even if you repeat its ID.
The command groups replicas by their Compose service label and uses the container ID for an unlabeled service.
For matching replicas, Compose represents consecutive host ports as a published range.
If the observed settings cannot describe one scaled service, select one replica at a time.
Use `--name` to set the project name and `--format json` to switch from YAML to JSON.

Review the generated file before sharing it. The output includes environment values, user labels, and host paths.
Generation can recover image health checks, published ports, network attachments, and supported mounts.
It cannot reconstruct the original project files, dependencies, service health check overrides, or volume contents.
If Compose cannot verify a required image or mount, it reports an error before writing the model.

## Share a project through an OCI registry

Use `container registry login REGISTRY` for a private registry.
The Swift OCI client looks for credentials in the same macOS Keychain domain as Apple Container.
It uses HTTPS by default. Replace the example registry, repository and tag with your own.

```sh
container compose -f compose.yaml -f production.yaml publish --dry-run registry.example.org/team/site:v1
container compose -f compose.yaml -f production.yaml publish registry.example.org/team/site:v1
container compose -f oci://registry.example.org/team/site:v1 config
container compose -p site -f oci://registry.example.org/team/site:v1 up -d
```

The last two commands read the project from the registry.
Relative paths use the downloaded project's directory unless you set `--project-directory`.
The default project name still comes from the working directory when the project has no `name`.
For repeatable deployments, replace the tag with the `@sha256:...` reference printed by `publish`.
Review the project before running it. A remote project can execute commands, mount host files and use values from the local environment.
The plugin asks for confirmation before applying remote changes. Pass `--yes` on `up` or `create` only when you trust the source.
Set `COMPOSE_EXPERIMENTAL_OCI_REMOTE=false` to disable remote loading.

Publication validates every profile, preserves file order, and keeps interpolation expressions for the consumer.
The plugin packages referenced `extends` parents, nested includes, and label files.
It rewrites the references to use filenames in the artifact.
Local files that publication packages must resolve inside their source project directory, including when a path uses a symbolic link.
Use `-f -` to publish a project from standard input.
The primary layer for this input is `stdin.yaml`.
Give each buildable service and job an explicit image name before publishing.
For services with both `build` and `image`, publication attempts to push the service image and each extra build tag to its own repository.
Missing local tags and failed service image transfers produce warnings. Build the project first if the registry needs the new images.
See [how Compose pushes service images](#push-images).
Without `--oci-version`, Compose tries OCI 1.1 first.
It retries with OCI 1.0 for a 4xx response reported for the manifest tag URL, except HTTP 401, 403, and 407.
For example, HTTP 422 and 429 on that request both trigger a retry.
An error reported for a separate token endpoint fails publication.
Choose `--oci-version 1.0` or `--oci-version 1.1` to require a specific format.

To opt into the independent OCI plugin for project artifact publication, select its installed executable explicitly:

```sh
container compose publish --oci-plugin /opt/homebrew/libexec/container-plugins/oci/bin/oci registry.example.org/team/project:latest
```

Select an executable you trust with project contents and the registry's credentials.
Compose checks contract version 2 and the `artifact-publish-v1` capability before transferring service images and passes scoped registry authorization through standard input.
Version and capability responses establish compatibility, not trust.
Older version 2 executables without this capability are rejected before publication.
The plugin receives the existing CA file selection and may use an explicitly trusted HTTPS token origin from `--oci-token-origin`.
HTTP plugin publication supports only anonymous numeric loopback.
An incompatible executable or failed transfer stops publication instead of switching to the native transport.
Only an explicit compatible final-tag rejection can trigger the OCI 1.0 retry.
Service image transfers and source resolution still use the native transport.
The plugin option cannot be combined with `--app`.
Without `--oci-plugin`, publication uses the native transport and does not look for the plugin.

- By default, `env_file` entries on services, jobs and `pre_start` steps use opaque filenames. Their contents stay on the Mac. A required file that you omit still needs a replacement when someone loads the project.
- `--with-env` adds the referenced environment files, including include-level files, as readable layers.
- Publication includes `label_file` contents even without `--with-env`.

An include can read its own `.env`.
Set `include.env_file` to `/dev/null` to suppress that default or select a different file explicitly.
Each nested include makes its own selection, even when it shares a directory with its parent.

Anyone who can pull the project can read the included files.
Check the publication preview before you confirm.

The following options control image references.

- `--resolve-image-digests` adds an override layer with pinned service and job images. If a digest cannot be resolved, Compose exits before publishing the project tag.
- `--app` resolves the digests first, publishes the project tag, copies those same image digests, and publishes an application index referring to the Compose manifest. Registries without a referrers API use a digest-derived tag.

For a nested image index, `--app` preserves child manifests and layers by digest.
When appending to a digest-derived referrers index, Compose preserves existing descriptors, including their embedded OCI data.
If copying an application image or publishing the application index fails, the command fails and the Compose project tag remains in the registry.

Review source files, inherited definitions and inline config content before publication.
Compose asks for consent when it finds bind declarations, host device paths, inline config data, or likely credentials.
It also asks about published label files and any environment files it detects but leaves out.
Compose checks source declarations even when a later file overrides them. It also scans inherited definitions.
The prompt describes the declarations without printing suspected credential values.
The check can miss sensitive values.
Pass `publish --yes` to approve publication without a prompt.
`publish --dry-run` still checks the source and can ask for consent. It skips image digest resolution and uploads.
It does not upload bind sources, build contexts, or files referenced by `secrets` and `configs`.
Keep the total Compose source and environment layers within 64 MiB.
The loader verifies downloaded digests and sizes, rejects unsafe layer names and writes private files under `~/Library/Caches/container-compose/oci` or `$XDG_CACHE_HOME/container-compose/oci`.
These files can contain credentials.

For a disposable HTTP registry, put `--insecure-registry HOST:PORT` before `-f oci://...` when loading.
This global option applies to Compose artifacts. Service image pulls and pushes still use HTTPS.
When publishing, put the boolean `--insecure-registry` after `publish`.
This option covers only the destination registry and images on that same host and port.
The Swift registry client skips Keychain credentials for those HTTP requests.
Use HTTPS for shared or private registries.

## Convert a project with Compose Bridge

Use a trusted transformation image.
It receives the resolved project at `/in/compose.yaml`, including environment values and the contents of local secrets and configs.
The plugin runs each transformation with networking disabled.
Treat the generated files as sensitive.

```sh
container compose bridge transformations list
container compose bridge convert -t example/transformer:1 -o manifests
container compose bridge transformations create --from example/transformer:1 custom
container compose bridge convert -t example/transformer:1 --templates custom/templates -o preview
```

`bridge transformations list` shows a table by default. It accepts `table`, `pretty`, and an empty format for the table.
Use `--format json` for an array or `--format '{{json.}}'` for one object per line.
Format names ignore case. The `--quiet` flag prints only image references and ignores `--format`.

The default transformation is `docker/compose-bridge-kubernetes`.
The Docker Compose reference checkout sets `LICENSE_AGREEMENT=true` for every transformation.
Apple Container Compose forwards that value when you set it in the host environment.
Set it for `bridge convert` if the image requires it and you have accepted its license.
The smoke test uses a local transformation image and leaves the default image's license flow untested.
The optional templates directory mounts read-only at `/templates`.
Repeat `-t` to run multiple images in order with a shared `/out` directory.

The default output directory is `out`.
For a nonempty directory, confirm replacement at the prompt or pass `--yes`.
Choose a directory that contains none of the inputs to the conversion.
Even with `--yes`, Compose preserves loaded Compose files, environment and label files, file-backed configs and secrets, and the templates directory.
It also refuses to replace an existing directory inside the templates.
The plugin stages the output and replaces the directory after all transformations succeed.
A failure leaves existing output in place.
`bridge transformations create` requires a new path and uses a local build to extract `/templates`.
The generated project includes a Dockerfile.
Bridge commands reject `--dry-run`.

## Attach to a running replica

Use `container compose attach --index 2 web` to stream new output from one running replica without a prefix.
For a supervised start, `attach` drains the final output and returns that start's exit code when available.
The stream ends even if Compose restarts the replica or removes a detached `run --rm` container.
For a running Linux guest started with `container start`, `attach --no-stdin` streams native output and returns the exit code when the runtime supplies it.
Use `logs --follow` to include earlier lines or follow restarts.

To accept input, set `stdin_open: true` before Compose creates the service.
The supervisor keeps the channel open between attachments.
A detached `run -d -T` accepts piped input by default.
When the pipe closes, the one-off guest receives EOF and `attach` continues to read the output.
Pass `--interactive=false` to `run` to start with closed input.
Use `attach --no-stdin` for output only.

For a service with `tty: true`, use a local terminal or pass `--no-stdin`, even when the guest has closed stdin.
When stdout is a terminal, `attach` sends its dimensions to the selected supervised replica or detached `run` container and follows window changes.
On attachment, Compose briefly changes the width by one column so terminal applications can redraw even when the size has stayed the same.
Interactive `run` and `exec` also follow terminal resizes.
If you pipe input into `exec` while stdout is a terminal, pass `-T` to disable TTY allocation.
Press Ctrl+P followed by Ctrl+Q to detach and leave the guest running.
To change those keys, pass `--detach-keys=ctrl-a,ctrl-d` or set `detachKeys` in the Docker CLI's `config.json`.
The command-line value takes precedence over the file in `DOCKER_CONFIG` or `~/.docker`.
The plugin returns zero on a keyboard detach.
For a non-TTY guest, Compose sends those bytes to the guest and preserves separate stdout and stderr streams.

By default, `attach` forwards signals such as INT, TERM, HUP, USR1, and ALRM to a non-TTY guest.
Pass `--sig-proxy=false` to stop forwarding.
INT and TERM end the local client with status 130 and 143, respectively.
A TTY guest receives control characters through its terminal.
Apple cannot reconnect stdin after the supervisor exits or for a guest started directly with `container start`.
Use `attach --no-stdin` for available native output or `exec` to start a new process.

## Use existing containers by project name

`attach`, `commit`, `cp`, `exec`, `export`, `images`, `port`, `stats`, and `top` select containers from Apple inventory.
With `-p` or `COMPOSE_PROJECT_NAME`, these commands can use a project even if its Compose file is missing or invalid.
For project-scoped calls without either setting, Compose loads the project to determine its name.
These commands can select a service that still has a container but no longer appears in the file.
`attach`, `commit`, `cp`, `exec`, `export`, `port`, and `top` skip `pre_start` helpers and containers without the Compose configuration hash.
`exec -e KEY` still uses the shell and the selected dotenv files.

Pass `-p PROJECT` without `-f` or `COMPOSE_FILE` to use labels directly with `ps`, `logs`, `events`, `wait`, or `volumes`.
The same rule applies to `start`, `restart`, `stop`, `down`, `rm`, `kill`, `pause`, and `unpause`.
When the shell or initial dotenv file sets `COMPOSE_PROJECT_NAME`, these commands try to load the model first.
If a discovered file fails to load, Compose warns and uses labels.
An invalid initial dotenv file or an invalid file selected with `-f` or `COMPOSE_FILE` stops the command.

With a project name from the environment, a service missing from the model can trigger silent label lookup for these commands.
For `restart`, `wait`, and calls that supply both `-p` and `-f`, Compose requires the service to appear in the loaded model.
Use exact service names with `ps`, `logs`, `events`, `volumes`, `wait`, `stop`, `down`, `rm`, `kill`, `pause`, and `unpause` to match container labels.
Commands such as `stop` can accept a pattern during model validation and still match labels using the original argument.
`wait` accepts names from inactive profiles.
In label-based mode, `logs`, `stats`, `volumes`, and `wait` preserve the case of the project name.
The other commands in this section use lowercase project labels.

## Format inventory and statistics

`ps` reads `psFormat` and per-container `stats` reads `statsFormat` from `$DOCKER_CONFIG/config.json`.
If `DOCKER_CONFIG` is unset or empty, Compose looks in `~/.docker/config.json`.
A nonempty `--format` takes precedence. Use `--format table` to override a configured template.
`ps --quiet`, `ps --services`, `stats --aggregate`, and `stats --all-projects` ignore these preferences.
When Compose reads preferences, it warns about malformed JSON or a supported preference with the wrong type.
In a valid object, the last string for each preference takes effect. Nulls and mistyped values leave the preceding string in place.

`ps --format json`, `volumes --format json`, and per-container `stats --format json` print one JSON object per row.
`ls --format json` prints an array.
`images --format json` prints an array for a nonempty result and `null` for an empty result.
`volumes SERVICE` lists project volumes mounted by running containers of the named service.

`ps`, `volumes`, and per-container `stats` support Docker output templates.
Use a field name from the command's JSON output, or use `{{json .}}` for the entire row.
The `table` prefix adds headers. Use `\t` to separate columns.

```sh
container compose ps -a --format '{{.Service}} health={{.Health}} exit={{.ExitCode}}'
container compose ps --format '{{.Label "com.docker.compose.project"}}'
container compose ps --format '{{json .Publishers}}'
container compose volumes --format 'table {{.Name}}\t{{.Driver}}'
container compose stats --no-stream --format '{{.Name}} {{.CPUPerc}}'
```

Use pipelines, nested expressions, variables, and `if`, `with`, or `range` blocks.
For example, this command prints one line for each published port.

```sh
container compose ps --format '{{range .Publishers}}{{.URL}}:{{.PublishedPort}} {{.Protocol}}{{println}}{{end}}'
```

The formatter provides Docker helpers such as `json`, `join`, `split`, `pad`, `truncate`, `title`, `upper`, and `lower`.
It also supports comparisons, Boolean expressions, indexing, slicing, escaping, and formatted output through `printf`.
Use `.Label` on containers and volumes.
The Swift implementation limits the work and memory a template can consume.
Go process addresses, including `%p` for a slice, and exact Go error messages are outside this interface.
`stats` accepts one service name and shows running containers by default. Use `--all` to include stopped containers.
Use `--aggregate` to sum usage by project and `--all-projects` to include every project.
Both flags require you to omit the service name. With `--all-projects`, omit `--project-name` too.
These views support table and JSON output. They also accept `pretty` and `{{json.}}` as aliases.
Use `--no-stream` for a single sample without terminal control sequences.
Streaming keeps checking for new containers when no service matches or the last matching container stops.
If a container disappears or restarts during a sample, Compose skips that container for the sample.

## List guest processes

Run `container compose top` for the project or `container compose top web` for one service.
Each row identifies the service, replica, user, guest PID, parent PID, and command.
Process IDs belong to the replica's Linux VM.

The plugin runs `ps` as the service user.
If the guest lacks `ps` on `PATH`, Compose checks a BusyBox entrypoint and the paths `/bin/busybox`, `/usr/bin/busybox`, and `/busybox`.
The BusyBox fallback needs the `sh` and `ps` applets.
With a shell, Compose excludes its own probe from the listing.

## Watch container events

`events` polls every half second. It reports creation, start, stop, removal, and health changes for selected services.
It includes observed `pre_start` helpers and excludes one-off `run` containers.
Project labels alone can make a container visible in the event stream.
The following command prints matching events from the last ten minutes and then follows new events.

```sh
container compose events --since 10m --json web
```

Use `--until` to end the stream at a specific time.
Both bounds accept Unix seconds, ISO 8601 timestamps and durations relative to the current time.
For example, `--since 1h --until 5m` selects the period from one hour ago to five minutes ago.
Compose keeps the latest 256 recorded events per project on the Mac.
Replay includes observed lifecycle and health transitions, including events for removed replicas while those records remain.
The plugin combines this history with the creation and start times that Apple still reports.
Polling can miss short-lived states, especially for changes outside Compose.
Neither source provides a complete audit log.

## Project loading

The loader searches the working directory and its parents for `compose.yaml`, `compose.yml`, `docker-compose.yml`, or `docker-compose.yaml`.
Discovery also loads a matching override file.
Explicit `-f` options replace discovery and merge files in order.
Use `-f -` for standard input.
The shell expands an unquoted `~`.
A literal `~/` in `-f`, `COMPOSE_FILE`, or `--project-directory` names a directory under the current directory.
Use an absolute path such as `"$HOME/project/compose.yaml"` to avoid ambiguity.

Project name precedence starts with `-p`, then `COMPOSE_PROJECT_NAME`, the last top-level `name`, and the directory name.
`--project-directory` sets the base directory.
`--compatibility` uses underscores in generated container names and disables normalization for `config`.
`COMPOSE_COMPATIBILITY` changes the name separator only.

Apple Container limits container and network names to 63 bytes and volume names to 255 bytes.
Compose shortens longer generated replica, one-off, network, and volume names with a stable hash.
The shortened names retain the replica number or one-off suffix.
If a generated network name contains uppercase letters or ends in punctuation, Compose uses a lowercase name with a hash of the original project and network key.
For example, `Front` and `front` create distinct networks.
`config` and ownership labels retain the logical project, service, and network keys.
Explicit names such as `container_name`, `run --name`, and network `name` must fit Apple's limits.
Compose uses external network and volume names as written.
Use `ps -a` to see the Apple container IDs.

The loader supports local includes and inheritance, YAML anchors, merge keys, `!reset`, `!override`, extension fields, and profiles.
It expands variables before it merges each file.
Later definitions merge `networks`, `models`, and `depends_on` by name, including when one file uses a list and another uses a mapping.
Mounts merge by container target. A later `command`, `entrypoint`, or `healthcheck.test` replaces the earlier declaration.
Use `!reset` to remove an inherited value or `!override` to replace a value without merging it.
An enclosing `!override` preserves the order of nested assignment lists.
Compose applies nested `!reset` directives inside the replacement. Docker Compose v5.8.1 can keep the tagged values instead.
When two files supply build arguments, environment variables, labels, annotations, or sysctls, the loader compares names up to the first `=`.
The last value for a name keeps its first position in the merged list.
Values can contain more equals signs.
Resource names can start with `x-`.
Docker Compose v5.8.1 can mistake a network named `x-network` for an extension and report an undefined network named `#extensions`.
The plugin keeps the declared name, as [Compose Go's TestXService](https://github.com/compose-spec/compose-go/blob/main/loader/loader_test.go) requires.
It also keeps literal `x-` keys in label, driver option, and IPAM option mappings.
Some Docker Compose versions group these entries under `#extensions`.

The process environment takes precedence over dotenv values.
Use repeated `--env-file` options to select explicit files.
Use `--env-file /dev/null` to skip the default `.env` file.
The null device contributes no values and leaves other explicit files in effect.
`env_file` on a service supplies the guest environment.
Service `environment` entries override those values.
An unassigned variable with no value in the project environment removes the image's value.
An explicit empty string sets the variable to an empty value.
Use `format: raw` on an `env_file` entry to keep quotes and dollar signs literal.
The raw reader accepts up to 65,535 bytes per line, excluding the newline.
The limit counts leading whitespace, a UTF-8 byte order mark, and the carriage return in a CRLF line ending.
With the default format, double quotes allow escapes and interpolation. Single quotes preserve literal values.

An included project reads its own `.env` unless you specify `include.env_file`.
The parent project's environment takes precedence.
Relative paths in `include.env_file` start in the declaring project, even if the include sets `project_directory`.
A leading `~` in this field names a literal directory.
Nested includes keep their environment when a service inherits a definition or combines several files.
The plugin can mount an [environment-backed config](https://github.com/compose-spec/compose-spec/blob/main/08-configs.md) from an included project.
Docker Compose v5.8.1 can reject that declaration because the loader adds `content` before it checks the parent project for conflicting sources.
For a file you use with both CLIs, declare the config in the root project and supply its value there.

For jobs, `config` keeps the paths in `env_file` and `label_file`.
The plugin reads those files when you run a manual job or register a scheduled job.
An unrelated job with a missing file does not prevent you from starting a service.

The deprecated root `--workdir` changes the project directory after the CLI selects its command defaults.
Prefer `--project-directory` to select both directories together.

Naming a disabled service activates its [profiles](https://github.com/compose-spec/compose-spec/blob/main/15-profiles.md).
For example, if `app` requires `db` and only `db` has the `data` profile, `up app` fails.
Use `up app db` or `--profile data up app` to enable the dependency.
The first command checks the selected services and their dependencies along with services already active.
The second also checks the other services in `data`.
For an already active service outside the selection, Compose follows required dependencies only.
An optional dependency that shares the target's profile stays outside that check unless you select it or enable the profile.
For `stop`, `down`, `rm`, `kill`, `pause`, and `unpause`, Compose checks the configured profiles before it selects an inactive service.
An unrelated service or job in that service's profile stays inactive unless you enable the profile.
Quote service patterns to keep the shell from expanding them.
A pattern alone matches active services.
For `build`, a literal service can also activate the profiles of linked build contexts.

The plugin applies the same selection rules to `config`, `create`, `up`, `scale`, `run`, `watch`, `build`, `pull` and `push`.
An unrelated service's missing environment file does not block `config SERVICE`.
The plugin reads required files for the services it renders, including services that a literal target enables.
Docker Compose v5.8.1 can check dependencies before enabling a named service or omit its file labels.
The plugin enables named services first and preserves labels during [file resolution](https://github.com/docker/compose/blob/main/internal/projectloader/loader.go).
It also rejects an undefined named volume on a service that the selection enables.
Docker Compose v5.8.1 can render that service without checking the volume.
Use `config --no-consistency` to inspect the unresolved model.
For `up --no-deps` and `run --no-deps`, the plugin checks the dependency graph but skips environment and label files for excluded services.
Docker Compose can fail while reading those files before it applies `--no-deps`.
Service and job profile names must start with an ASCII letter or digit.
The remaining characters can also include dots, underscores and hyphens.

| Input | Effect |
| --- | --- |
| `COMPOSE_FILE`, `COMPOSE_PATH_SEPARATOR` | Select files and a separator when `-f` is absent |
| `COMPOSE_ENV_FILES`, `COMPOSE_DISABLE_ENV_FILE` | Select dotenv files or disable automatic `.env` loading |
| `COMPOSE_PROFILES`, `--profile` | Enable profiles, with `--profile '*'` for all profiles |
| `COMPOSE_COMPATIBILITY` | Select underscore-separated container names |
| `COMPOSE_REMOVE_ORPHANS`, `COMPOSE_IGNORE_ORPHANS` | Request orphan cleanup or suppress orphan warnings |
| `DOCKER_DEFAULT_PLATFORM` | Supply the platform when a service omits it |
| `CONTAINER_DEFAULT_PLATFORM` | Supply the Apple platform when both the service platform and `DOCKER_DEFAULT_PLATFORM` are unset |

`config --quiet` validates without printing the model.
By default, `config` writes YAML.
Use `-o PATH` to save a rendered model or digest lock.
Compose truncates an existing regular file in place and preserves its inode and mode.
It follows symbolic and hard links. A dangling symbolic link creates its target if the target's parent exists.
For example, if `current.yaml` is a symbolic link to `rendered.yaml`, `container compose config -o current.yaml` updates `rendered.yaml`.
A new file uses mode `0666` filtered by the process umask.
Compose rejects special files such as FIFOs and requires the parent directory to exist.
If the write fails after truncation, the file can contain partial output.
The value `-` names a literal file. Omit `-o` to use stdout.
Resource listings, hashes, variables, and interpolation environment output always go to stdout and leave the named file alone.
Docker Compose v5.8.1 includes each job's generated `name` in YAML output, even though its input schema rejects the field.
The plugin follows that [YAML convention](https://github.com/compose-spec/compose-go/blob/main/types/jobs.go).
Use `config --format json` to omit generated job names, or remove those names before you reuse the YAML as input.
Digest lock files omit the generated names.

`--services`, `--images`, `--networks`, `--volumes`, `--profiles`, and `--models` list project entries.
`--services` lists dependencies before their consumers in a resolved project.
`--images` lists images for selected services and enabled manual and scheduled jobs.
It also lists `type: image` sources and `pre_start` images when they differ from the workload image.
It skips services that rely entirely on an external provider.
`--models` prints model references, such as `ai/smollm2`, without filtering by positional service arguments or reading service environment files.
Resolved JSON keeps root extensions and omits extensions inside typed service, job, and resource declarations.
YAML keeps those nested extensions.
`--variables` describes expressions and defaults without evaluating required expressions.
It checks the structure of declarations without resolving service environment files or validating the full schema.
Use `config --quiet` for a validation check.
`--environment` prints the interpolation environment, which can contain credentials.
Treat rendered configurations and environment output as sensitive.

`--no-interpolate`, `--no-normalize`, `--no-path-resolution`, `--no-env-resolution`, and `--no-consistency` control separate loading stages.
`config SERVICE` checks fixed container names for conflicts among the services it renders.
Resource listings skip that check.
With `--no-consistency`, you can inspect a cyclic graph or list each service in the cycle once.
Selecting a service still requires its nonoptional dependencies to exist.
`--no-interpolate` renders the full model, even when you name a service, and preserves explicit false values and unresolved declarations.
It omits resolved secret values that Docker Compose can expose in `x-#value`.
Typed output also removes the reserved `x-#value` field from secret declarations.
The plugin warns about config labels, secret labels, and secret driver options because Apple Container has no Swarm object store.
It keeps those declarations in the model, including numeric secret driver options that Docker Compose can reject.
The root model can resolve `COMPOSE_PROJECT_NAME` in bare declarations.
An include can also resolve bare names in an `environment` list from its own dotenv files and those of parent includes.
The root project's dotenv values and unrelated shell variables stay out of that lookup.
Quoted `env_file.required` values and an explicit empty `format` remain strings.
Use `--no-env-resolution` to keep the service's environment file paths while still resolving label files.
With normalization enabled, JSON shows an empty service environment list or build argument list as `null`, while YAML shows `[]`.
Add `--no-normalize` to keep the original empty lists in both formats.
An initialization step inherits the service's resolved project name unless the step overrides that variable.
With `--no-interpolate`, a bare variable declared on the step stays unassigned.

The loader expands short port ranges and deprecated `external.name` mappings after each file.
An unresolved short port can keep other short ports in the same list unexpanded.
It does not undo a range expanded in an earlier file.
Use `external: true` and a separate `name` field for an external resource.
The loader checks external volumes, config sources, and secret sources before it filters unused resources.
For device reservations and `gpus`, specify either `count` or `device_ids`. Omitting both requests all devices.

`config --hash '*'` prints service hashes in Docker Compose's field order.
The hash excludes the service's `pull_policy` but includes a policy inherited by a `pre_start` step.
Pass a comma-separated list to hash selected services without reading other services' label or environment files.
With `--hash '*' --no-interpolate`, the plugin keeps variable expressions literal and still loads the selected service files.
Use `--no-env-resolution` to leave service environment files unresolved.
The plugin uses a separate internal hash to detect changes to Apple resources and generated files.
`--resolve-image-digests` pins services, jobs, initialization steps and image-backed mounts.
It keeps existing digests and resolves tags at the registry, even when the Mac has an older copy.
Resolving a tag downloads no image layers and leaves the Apple image store unchanged.
`--lock-image-digests` writes a smaller override file. It omits `pre_start` steps and warns when they specify an image because merging the list would duplicate the steps.
You can review and reuse the lock with the following commands.

```sh
container compose config --lock-image-digests -o compose.lock.yaml
container compose -f compose.yaml -f compose.lock.yaml config
```

## Load a project from Git

Use a Git URL ending in `.git` for HTTP or HTTPS.
The loader also accepts SSH, Git protocol, and `github.com/OWNER/REPO` references.
Use `#REF:PATH` to select a file or directory within the checkout.

```sh
container compose -f 'https://example.org/team/site.git#main:deploy/compose.yaml' config
container compose -f 'https://example.org/team/site.git?tag=v1&subdir=deploy' config --services
```

Query selectors include `branch`, `tag`, `ref`, `subdir`, and `checksum` or `commit`.
Pin a commit for repeatable results.
The plugin checks paths against the checkout root and rejects conflicting selectors.
A repository can refer to other projects through `include` and `extends`.
Review every source before you allow it to run on the Mac.
Set `COMPOSE_EXPERIMENTAL_GIT_REMOTE=false` to disable Git projects.

## Service lifecycle

The plugin finds containers by their `com.docker.compose.*` labels.
Lifecycle commands require the Compose configuration hash to select service workloads, including when you omit service names.
`down` also removes `pre_start` helpers for the whole project or for the services you name.
If a retained helper cannot be removed, Compose warns and continues with the other resources.
Compose checks the project, service, replica, configuration hash, and image digest before it reuses or replaces a container.
An existing native container can still block a name Compose needs.
A local file lock prevents overlapping changes to the same project.

Another client can remove a replica after Compose lists it.
If a stop, restart, or removal then fails, `stop`, `restart`, `down`, and `rm` check the Apple inventory again.
If the replica is gone, Compose reports `Skipped`, removes its generated files, and continues with the other replicas.
`restart` leaves the missing replica out of `pre_start` and `post_start` hooks.
The command still fails if the replica remains, another container has taken its name, or Apple cannot return the inventory.
Failures while running service hooks still stop the command.

With `--remove-orphans`, `up` and `down` remove obsolete service containers and finished one-off runs.
This cleanup also runs when you name a service.
`down --remove-orphans` also stops running one-offs for services it tears down.
Other running one-offs stay up.

In [label-based mode](#use-existing-containers-by-project-name), lifecycle commands recover dependency order from the container labels.
The labels record the condition and restart flag but omit `required`.
`start` requires the recovered prerequisites of each selected service.
With only the labels, `restart` warns if a condition fails and continues.
Restart and teardown can proceed if a prerequisite is gone.
For a legacy label with just a dependency name, Compose waits for health if the dependency has a health check, or for a running container otherwise.
Supply `-f` to use the current file's dependencies, hooks, or profiles.

Use `--all-resources` before `up` or `create` to include declared networks and volumes that have no selected consumer.
For example, if every service belongs to an inactive profile, `container compose --all-resources up --no-start` prepares retained networks and volumes without creating service containers.
`create` accepts an empty service selection. Without `--all-resources`, it skips resources without selected consumers.
`up` accepts an empty service selection with `--all-resources` or when a scheduled job is enabled.
An explicit unknown service still causes an error.

Compose saves the stop signal and grace period when it creates a container.
Editing the file leaves these settings unchanged until you recreate the container.
Compose converts `stop_grace_period` to whole seconds toward zero, so `-500ms` gives a timeout of zero.
If the timeout is negative, Compose sends the stop signal and waits for exit without a deadline.
Use `--timeout` with `stop`, `restart`, `down`, or `up` to override the saved timeout in seconds.

`depends_on` supports `service_started`, `service_healthy`, and `service_completed_successfully`.
A service can depend on other services only.
An optional dependency in an inactive profile stays disabled.
The plugin omits it from the selected configuration and the `com.docker.compose.depends_on` label on new containers.
With `--no-deps`, the label retains only dependencies you also select.
For example, `up --no-deps app db` retains the link to `db`, while `up --no-deps app` omits it.
When a client sets `depends_on.db.restart: true`, `up` restarts the selected client if it replaces `db`.
`create` and `up --no-start` stop that client when they replace `db`.
Run `start` to start both services in dependency order.
Automatic retries of the database alone leave the client running.
`start app` starts existing replicas of the app and its prerequisites.
`restart db` includes dependents that set `restart: true`.
With a Compose file, Compose checks each required condition before stopping the dependent, so a failed health check leaves a running client available.
`restart --no-deps db app` checks the same conditions between the two named services without adding other dependents.
For `service_completed_successfully`, Compose accepts an attached start's exit status or a matching supervisor result.
It can also observe an independently started Linux dependency while the guest is running.
The final `--wait` check reuses that observation only if Apple still identifies the same start.
Later commands cannot recover the independent exit status.
An unknown exit status cannot satisfy a required completion condition.

Services that wait for the same dependency and condition share the result.
If any selected service requires that condition, failure interrupts services still waiting to start and closes in-flight Apple client requests.
An Apple server can finish an accepted start after the client exits. Check `container compose ps -a` to see which guests started.
Compose reports replicas it could not start and distinguishes a failed requirement from an interrupted start.
It warns once for each optional consumer that the interruption prevented from starting.
If all waiting consumers mark the condition optional, they can start after a failed check or timeout.
`--wait-timeout` on `up` and `start` gives each shared health or completion condition its own deadline, even without `--wait`.
A value of zero sets no deadline.
The final `--wait` readiness check starts a separate timeout after startup and skips services scaled to zero.
That check requires each selected completion dependency to exit successfully, even if the consumer could start without it.

`up --wait` streams new output until readiness succeeds or fails.
If you name services, Compose streams those services and still checks the readiness of their selected dependencies.
Use `attach: false` in the service definition or `--no-attach SERVICE` on the command line to omit a service's output.
Use `up -d --wait` to wait without streaming service output.
An unhealthy result or a readiness timeout leaves running services available for inspection with `ps` and `logs`.

For ordinary foreground `up`, service names determine how long the command stays open.
For example, `up --attach-dependencies app` shows dependency output and returns when the app's replicas finish.
With no service names, Compose waits for the attached services.
Repeat `--attach SERVICE` to select the services whose output you want, including services that set `attach: false`.
`--no-attach SERVICE` takes precedence over that inclusion.
If you exclude all service output, Compose waits for the named services or, by default, all selected service replicas.
The menu can still toggle watch, detach, or stop.
Press `l` to view the last 20 lines from each attached replica.
If the attachment list is empty, the menu reports that no services are attached.
Use `container compose logs SERVICE` to request output from an excluded service.
`up --no-start` skips log attachment selection. It still validates `--exit-code-from` and rejects incompatible attachment flags such as `--attach` with `--attach-dependencies`.

During attached `up`, SIGINT and SIGTERM interrupt startup and stop the selected services.
The command exits with status 130.
`--abort-on-container-exit`, `--abort-on-container-failure`, and `--exit-code-from` also take effect while another service waits for a dependency.
Compose ignores exits caused by planned replacement and excludes replicas that never started.
Exit monitoring includes selected replicas whose logs you exclude with `--no-attach`.
It can react to a single supervised attempt before the restart policy finishes.
If an observed container disappears or changes identity and Compose lacks a matching result, foreground exit monitoring can fail.

The plugin reads health checks from the image configuration when the service does not replace them.
Use `healthcheck.disable: true` to disable the image check.
The plugin runs `CMD` or `CMD-SHELL` checks with `container exec` and honors the interval, timeout, retry count, start period, and start interval.
If you set `start_interval`, set `start_period` in the service too.
Each nonzero duration must be at least 1 ms.
Docker Compose and this plugin check those requirements at launch, so `config` can still render a file that fails to start.
`ps` reports `starting`, `healthy`, or `unhealthy` for the current supervised start.
`up --wait`, `start --wait`, and `service_healthy` use that result. The first two accept a running container without a health check.
If a running container has a health check but no Compose supervisor, use `up --force-recreate` to start monitoring it.
Compose checks every replica in each poll. All replicas must be ready at the same time.
A pending check leaves the `--parallel` limit available for independent starts.
For an unhealthy container, the readiness error includes the latest failed probe's exit status and up to 10 lines and 2,048 bytes of its combined stdout and stderr.
A probe timeout reports the probe's time limit and omits partial output.
Compose filters control characters and redacts values it recognizes as credentials in the container environment.
Avoid printing secrets in health checks. The filter cannot recognize arbitrary sensitive output.
The plugin keeps this diagnostic in a mode `0600` file for the current start and clears it on recovery.
Service logs and health events omit probe output.
Repeated failures update the diagnostic without emitting another health transition.

`pre_start` runs init containers in declaration order after dependencies are ready.
If a step uses `volumes_from`, select the source service or list it in the service's `depends_on`.
Compose can create the source during the same `up`. With `--no-deps`, an unselected source must already exist.
An init step inherits the service's container settings.
Set `command: null` or `entrypoint: null` on a step to use the image default for that field.
The configuration model keeps distinct inherited configs, secrets, and devices even when they share a target.
At launch, a step's own volumes replace inherited volumes at the same target.
The loader merges service and step annotations for `config`.
Apple Container 1.8.0 cannot pass OCI annotations to the Linux runtime, so Compose rejects nonempty annotations at launch.
The step also inherits the service's networks, including an implicit default network.
The loader resolves environment and label file paths before it merges a step with its service.
An identical declaration on the step does not load the file twice.
If the step changes `format` or `required`, both declarations apply in order.
Declaring more networks adds them to the inherited set.
An explicit `network_mode` on the step takes precedence at launch.
A shared step runs once for the service.
A step with `per_replica: true` runs for each new replica.
The plugin records successful steps against the service configuration and container creation time.
A retry resumes at the failed step.
Recreating the container resets initialization.
`--dry-run` counts the remaining steps for each new or uninitialized replica.
Each attempt has a unique runner name and its own staged files.
Apple Container removes the runner on exit, including when the step fails.
Docker Compose can retain a failed runner for inspection.
Compose reports the launcher's exit status. A nonzero status can indicate a failed step, a launch error, or a lost connection.
If an interrupted creation request might still publish a runner, Compose keeps its mounts and warns.
Apple Container 1.8 accepts a name for deletion and cannot check that the name still refers to the same creation.
Compose avoids forcing automatic removal in that case.

`post_start` and `pre_stop` execute in a running service container.
The plugin stops a hook sequence on the first failure.
A failed `pre_stop` leaves the container running.
Hooks run without caller input.
In text mode, a failed hook reports up to ten recent lines and 2,048 bytes, preferring standard error.
JSON progress excludes guest output.
Avoid printing sensitive values in a hook.
Use a command array such as `["sh", "-ec", "one && two"]` for shell operators.
You can set or remove inherited environment values in hooks and `exec`.
Compose applies the changes to the process environment through the Swift client.
The guest needs no `env` executable.
Apple Container does not support privileged hooks or privileged exec.

A null or omitted `entrypoint` keeps the image entrypoint. Use `command: []` to clear the image command.
A non-null YAML `entrypoint` suppresses the image command. If you clear the entrypoint with `entrypoint: []`, set `command` to an executable and its arguments.
For example, use `command: ["/bin/sh", "-c", "echo ready"]` with `entrypoint: []`.
The pinned Docker Engine can inherit the image command when both YAML argument arrays are empty. Compose on Apple Container requires an executable in that case.
A blank CLI override such as `container compose run --entrypoint '' app` uses the image command when you omit a positional command.
To supply a replacement, use `container compose run --entrypoint '' app /bin/sh -c 'echo ready'`.

When attached, `run` and `exec` return the guest's exit status.
`run -d` returns after startup. Use `wait SERVICE` or `ps -a` to read the exit status of a retained one-off run.
Use `run --label KEY=VALUE` to override a service label. Use `KEY=` for an empty value.
`up --exit-code-from`, `--abort-on-container-exit`, and `--abort-on-container-failure` can follow existing Compose supervisors and running Linux guests started with `container start`.
The first option returns the selected service's exit code.
The other two stop the project on the first observed exit or the first observed failure, respectively.
Compose supervises managed service starts in the background, including detached starts.
It also records the results of retained attached and detached one-off runs when it can match the result to the same guest start.
If Apple reports the guest as stopped before Compose receives its exit status, `wait` keeps waiting while Compose observes that run.
A detached `run --rm` has a local worker that removes the finished container and its temporary resources.
For an attached `run --rm` or a `pre_start` step, Compose waits up to five seconds for Apple to remove the matching guest.
If Compose cannot confirm removal, it warns and leaves the staged files in place.
Cleanup preserves the status returned by the launcher.
The Apple CLI can return before the inventory shows a stopped guest.
Foreground commands and service supervisors allow up to five seconds for this transition.
Scheduled jobs keep checking in the background until they see a stopped guest or a different start.

For a running Linux guest started with `container start`, `wait` and `attach --no-stdin` can receive the exit code from the live Apple runtime.
The runtime must accept the observation before the guest exits.
Compose checks the API server, configuration, creation time, and start time before it waits on that guest's runtime endpoint.
When `wait` observes an independent exit, later `wait` and `ps` commands can recover the code while the same Apple API server still identifies the stopped start.
Apple Container 1.8 loses that start identity when its API server reloads.
Cancelling the wait closes Compose's local connection and leaves the guest running.
Apple's Linux runtime can keep the pending wait request until the guest exits.
Apple Container 1.8 omits historical exit codes from inventory.
`wait` and `ps` reuse a saved exit code only when the container identity and start time still match.
If no code is available, `wait` reports that the container stopped and `ps -a --format json` displays `null` for the exit code.

After an Apple API server restart, a Linux guest that exited can look identical to one that never started.
For these undated records, `ps -a` and `ls -a` report `stopped` unless Compose can confirm that the current server created the guest.
Use `ps --status stopped` to select the ambiguous records. They do not match `created` or `exited`.

`wait` requires at least one service name.
It prefers active containers, including managed retries, and falls back to stopped containers when none are active.
`wait` includes one-off containers and returns the last reported exit code.
If another container takes a target's name, `wait` reports the original target's termination.
It does not wait for the replacement or use its exit code.
While a schedule remains registered, its result file retains the 16 most recent recorded exits per workload.
A waiter that already saw a scheduled run can use its matching result after automatic cleanup, including for prerequisites.
If multiple containers finish in the same poll, Compose reports them in container ID order.
`wait --down-project` waits for all selected targets, then tears down the project and removes orphan containers.
Unselected services do not delay teardown.
Press Ctrl+C while `wait` is still waiting to cancel the local client and leave the guests running.
The Apple CLI reports start times to the second.
If a guest restarts within that second before Compose verifies the precise start time, the initial inventory can describe either start.

See [service settings](#service-settings) for resource limits and unsupported runtime fields.

## External providers

A service with `provider.type` runs a host executable.
Review the executable and the project before you start it.
An explicit mapping in the host environment takes priority over discovery.

```sh
export COMPOSE_PROVIDER_EXECUTABLES='{"database":"/opt/tools/database-provider"}'
container compose --dry-run up -d
container compose up -d
```

For local projects, the plugin also searches installed Docker CLI plugins and eligible absolute directories on `PATH`.
Remote projects require an explicit mapping for each provider type.
A mapping must name an absolute path to an executable file.

Provider output supplies environment variables to direct dependents.
For example, a provider service named `database` can supply `DATABASE_URL` by returning a prefixed `URL` value.
A raw value can replace an existing variable.
The plugin warns about a conflicting raw value without printing the value.
Compose can relay provider endpoints to Apple guests, including endpoints that listen only on the Mac's loopback interface.
Use `down` to stop the provider and remove project relays.
Keep the provider installed until teardown finishes.
If a provider fails during startup, run `down` with the original project files and executable to retry cleanup.
The plugin saves the provider type and identities needed to verify the project and executable.
It keeps provider options out of the registration.
For a local service that contains only `provider.type`, the saved registration can support teardown without the file.
Use `--remove-orphans` to include eligible registrations removed from the same project.
Services hidden by a profile stay registered.

## Model endpoints

Services and jobs with `models` receive `<NAME>_MODEL` and `<NAME>_URL`.
The plugin uppercases the model key and replaces hyphens with underscores.
Set `model_var` and `endpoint_var` on a service's model binding to choose other names.

Use `COMPOSE_MODEL_ENDPOINT` in the host shell to supply the base URL of a running model service reachable from an Apple Container guest.
For example, use the address and port of a service listening on the Mac's network interface.
An explicit endpoint works on its own. Set `COMPOSE_MODEL_RUNNER` to an absolute helper path as well if the plugin should prepare models with that helper.

Without an explicit endpoint, the plugin searches Docker's configured extra plugin directories, its user plugin directory, and standard installation paths for Docker Model Runner.
Set `DOCKER_CONFIG` to an absolute path to select a different directory for this lookup.
The helper must report an endpoint usable by the guest or the local relay.
Docker Desktop's internal DNS names do not resolve in Apple guests.
For a server on Mac loopback, set a plain HTTP endpoint with an explicit port, such as `http://127.0.0.1:12434/v1`.
IPv6 loopback also works with a bracketed address.
The plugin creates a private network for each consuming guest and rewrites the hostname in the guest URL.
This route requires networking and cannot serve `network_mode: none`.
Use a guest-reachable hostname for HTTPS.
The plugin pulls missing models and applies `context_size` and, with Docker Model Runner 1.0.6 or later, `runtime_flags`.

Run `container compose up -d` after changing the endpoint to recreate affected service containers.
Use the original endpoint with `start` and `restart` to reuse an existing container.

## Pause and resume services

Run `container compose pause web` to suspend every running replica of `web`.
Omit the service name to pause all active services.
One-off containers and scheduled jobs keep running.
Use `ps --status paused` to find paused replicas and `unpause web` to resume them.

The plugin sends STOP to the main process and freezes the other processes in a separate cgroup.
This keeps Apple's control channel available for resuming the guest.
The guest needs `/bin/sh`, `mkdir`, `rmdir` and a writable cgroup v2 hierarchy without nested groups.
The plugin checks each selected guest before sending STOP and attempts to resume the affected replicas if a later step fails.
If you interrupt a pause, run `unpause` before trying again.

Health probes pause with the service and retain their last result.
Compose blocks `exec` while paused and resumes a guest before its stop hooks run.
Apple still reports the VM as running. Processes started outside Compose after the pause can run in that VM.
The main process and its workers stop in separate steps, so this operation cannot provide an atomic snapshot.

## Copy files and tar streams

Use `SERVICE:PATH` for a guest path and a plain path for a host file or directory.
An upload selects every service replica by default.
The plugin checks the selected destinations before it starts writing.
A download selects one replica, preferring a running service.
Use `--index` to choose a replica or `--all` to include one-off containers.

```sh
container compose cp --index 2 ./settings.json web:/tmp/settings.json
container compose cp web:/tmp/settings.json ./copy.json
tar -cf - public | container compose cp - web:/tmp
container compose cp --index 2 web:/tmp/public - > public.tar
```

Use `-` for tar input or output.
For tar input, the destination directory must already exist.
The plugin spools input once in a private temporary directory and replays it for each replica.
Allow space for that archive and for any filesystem export.
A failure while writing one replica can leave earlier writes in place.

Copies preserve symbolic links by default.
Use `-L` to follow a source link.
Use `-a` to request numeric ownership for either a path or a tar stream.
The destination must allow those ownership changes.

| Destination or source | Behavior |
| --- | --- |
| Running guest with archive tools | Files, directories, tar streams, links, and numeric ownership |
| Running guest with a BusyBox binary outside `PATH` | The plugin checks known BusyBox locations and the image's BusyBox entrypoint for the required applets |
| Minimal guest without archive tools | Downloads use a filesystem export where possible, and the Swift client can upload regular files to verified root filesystem paths |
| Stopped root filesystem | Downloads use Apple's filesystem export, and uploads require a running guest |
| Stopped directory bind | Verified writable binds accept new files, directories, and tar entries with guest ownership `0:0` |
| Stopped disk volume | Verified offline disks support downloads, and writable disks also support file, directory, and tar uploads |

Apple's filesystem export omits mounts.
The plugin checks mount identity before it reads a bind source, a staged file, or a snapshot of a stopped disk.
It refuses unverified replacements, ambiguous mounts, and active disk attachments.
It also rejects unsafe archive paths and destinations that would overwrite a symbolic link.

For an upload without guest archive tools, every parent must exist and be a directory.
New files need root ownership and a nonzero mode that survives the guest's `022` mask.
An existing regular file must already have the required owner, group, and mode.
Use an image with archive tools for directory trees, writable mount destinations, and changes to file ownership.

On a read-only guest root, the plugin can still write to a verified writable bind, disk, or tmpfs mount.
For a stopped directory bind, the plugin stages new entries on the same host filesystem and checks the destination group before installation.
Apple reports shared files as `0:0` inside the guest, even after a guest `chown`.
For `cp -a`, every source entry must have numeric owner and group zero.
The plugin checks all headers before installing any files.
The Mac user who runs Compose owns the new host files, which inherit the destination group.
Tar members can precede their directory headers or omit those headers.
Relative symbolic links must stay inside the new tree.
To protect host data, the plugin refuses to overwrite existing entries or merge into an existing directory.
Start the guest to update an existing tree.

For stopped disk uploads, Compose starts a temporary network-disabled guest with the disk attached.
The original service stays stopped.
The helper requires the pinned BusyBox image in Apple's local store.
If the image is missing, run the `container image pull` command in the diagnostic.
The plugin never writes directly to Apple's disk image.

## Create an image from a replica

```sh
container compose commit --index 1 web local/site:debug
container compose commit --author "Example" -m "debug snapshot" -c 'ENV DEBUG=1' web local/site:verbose
```

By default, `commit` [pauses a running replica](#pause-and-resume-services) during the filesystem export.
It resumes that replica after success or failure. An already paused or stopped guest stays in its original state.
Use `--pause=false` to skip the process pause.
Apple Container 1.8 still freezes the running guest's root filesystem while it copies the disk snapshot.
It thaws the filesystem before it exports the archive.
If the resume step fails, run `container compose unpause SERVICE`.
For a named image, `commit` reports the manifest digest on stderr and leaves stdout empty.
When you omit the image name, the plugin prints a unique local `container-compose/commit` tag on stdout so you can find the snapshot.

The plugin creates a single-layer OCI image from the export and loads it through Apple Container.
It reads the original image by digest to retain fields that Apple omits from `image inspect`, even if the tag now points elsewhere.
The snapshot keeps the replica's entrypoint, command, health check, stop signal, and exposed container ports.
It excludes host port mappings and the generated `HOSTNAME` value.
An explicit `HOSTNAME` stays in the image.
Editing the Compose file after creation does not change the replica's saved settings.
Allow temporary disk space for the exported filesystem and the image archive.
The image can contain environment values, labels, and files written by the service. Check them before sharing it.

Repeat `--change` for `CMD`, `ENTRYPOINT`, `ENV`, `EXPOSE`, `HEALTHCHECK`, `LABEL`, `ONBUILD`, `STOPSIGNAL`, `USER`, `VOLUME`, or `WORKDIR`.
Quote each instruction to prevent your host shell from expanding variables.

```sh
container compose commit -c 'ENV PORT=8080' -c 'EXPOSE $PORT 9000-9002/udp' \
  -c 'HEALTHCHECK --interval=10s CMD test -s /tmp/ready' web local/site:checked
```

Each instruction sees the container environment and earlier `ENV` changes.
Assignments within one `ENV` instruction all see the same initial values.
Command text and `ONBUILD` triggers stay literal for later execution.
Use a JSON array to pass exact arguments to `CMD` or `ENTRYPOINT`.
The shell form uses the image's `Shell` setting or `/bin/sh -c`.
The last `HEALTHCHECK` instruction inherits any timing and retry settings it omits from the replica.
Use `HEALTHCHECK NONE` to disable the probe.
The plugin reads image-declared volumes from the OCI configuration and creates anonymous volumes for unmasked targets.
Use `ports` in the Compose file to publish a port to the Mac.

## Set guest proxy defaults

Compose reads the `proxies` object in `$DOCKER_CONFIG/config.json`, or `~/.docker/config.json` when `DOCKER_CONFIG` is unset.
Use `proxies.default` to set defaults for service containers, one-offs, scheduled jobs, and `pre_start` steps.

```json
{
  "proxies": {
    "default": {
      "httpProxy": "http://proxy.example.org:8080",
      "noProxy": "localhost,.example.org"
    }
  }
}
```

Compose adds uppercase and lowercase names for nonempty values of `httpProxy`, `httpsProxy`, `ftpProxy`, `noProxy`, and `allProxy`.
A row for the Docker endpoint replaces the entire default row, even when the row is empty.
For SSH connections, use the key `http://docker.example.com` for guest launch.
Compose uses Docker endpoint settings to choose the row. Guest launch needs no Docker daemon.

An exact-name service, provider, or `run` value takes precedence. Each letter case is a separate name.
For example, `environment: {HTTP_PROXY: ""}` supplies an empty `HTTP_PROXY` value and leaves `http_proxy` eligible for the default.
An explicit environment removal also masks its matching default.
Compose applies the defaults at container creation. The Compose model, service hashes, dry-run output, and provider relay exclude them.
For these ten proxy names, Compose keeps the guest values out of the Apple launcher's arguments and leaves the launcher's own proxy settings intact.
Compose writes the values to a temporary file with mode `0600` and removes it when the launch command exits.
If you force-kill Compose, the file can remain in the temporary directory.
The values are still visible in the guest environment and in container inspection output.
Recreate service containers to pick up edits to the default proxy settings.
For build arguments, see [named Buildx builds](#build-images).

## Jobs

Use `run JOB` for a manual job. A job can extend another job in the same file or in another local file.
Naming a disabled job activates its profiles.
A job can depend on services and other jobs.
`config` retains resources used only by enabled jobs, including jobs that have no active service consumer.
If a prerequisite belongs to a different inactive profile, enable it with `--profile` or set `required: false` to skip it.
The plugin leaves a skipped job's environment and label files unread.
Setting `triggers.manual: false` blocks manual execution, even as a dependency of another manual job.
With `run JOB`, pass `--service-ports` to publish the job's declared ports or `--publish` to supply explicit mappings.
This applies to scheduled jobs too. A manual run starts a new one-off container, as in Docker Compose's fallback for engines without the Jobs extension.
With the [Docker Jobs extension](https://github.com/docker/compose/blob/main/pkg/compose/jobs.go), a manual trigger of a scheduled job uses the registered ports and refuses different mappings.

`up`, `up --no-start` and `create` register schedules for jobs in active profiles, including when you select individual services.
For example, this job runs at 03:00 UTC on weekdays.

```yaml
jobs:
  report:
    image: alpine:3.22
    command: [sh, -ec, "date -u >> /reports/runs"]
    volumes: [./reports:/reports]
    triggers:
      schedule:
        - cron: "0 3 * * MON-FRI"
          timezone: UTC
          concurrency: forbid
          missed_fires: one
```

Each schedule accepts a five-field crontab string or a mapping with a `cron` field.
After loading each file, Compose converts schedule strings to mappings with a `cron` field.
Times default to the Mac's local time zone. The scheduler matches each elapsed minute in that zone.
Two schedules matching the same minute trigger one run.
Overlapping runs default to `forbid`. Set `concurrency: queue` to keep one pending fire until the current run exits.
Compose saves that pending fire with the schedule's identity and restores it when you resume the same schedule.
A temporary inventory or runtime preparation failure can leave the fire pending for retry.
Recovery reuses the recorded outcome of a prerequisite or adopts its matching run.
If Compose recorded the prerequisite's start attempt and cannot determine its outcome, it marks the prerequisite unavailable and skips another start for that fire.
Canceling a schedule clears its queue.
Compose consumes the pending fire before native container creation. An interruption between those steps can leave the guest unstarted.
A failed or interrupted create after acceptance consumes the attempt.
The default `missed_fires: one` catches up once after an interruption. Use `skip` to ignore missed minutes.

The plugin starts one local supervisor per scheduled job. It keeps the resolved configuration in memory.
Registration files under `~/Library/Application Support/container-compose/jobs` contain identifiers, a configuration hash and timing information.
When inventory fails for a due job, its supervisor checks again and applies the configured missed-fire rule.
After a Mac restart or supervisor exit, run `up` again with the trusted project configuration to resume schedules.
A resumed schedule respects its overlap policy while an existing job container is running.
It also tells running Compose observers on shared networks to refresh their hosts files.
This removes a job's stale address if the guest exited or disappeared while the supervisor was offline.
Compose can resume health checks and observe the exit of a matching running Linux guest.
This covers the scheduled job itself, a queued prerequisite job, and a regular service required to complete successfully.
Compose checks the current service replicas again before launching a dependent job.
If the guest stopped before recovery, Compose can settle the matching attempt from an exit record Apple exposes or Compose captured earlier.
A missing attempt, a different run, or a stopped guest without a known exit cannot satisfy `service_completed_successfully`.
Compose checks the replacement's launch settings before retiring the previous run.
It retries cleanup of retired job volumes from a saved record and checks ownership and attachment before deletion.
The plugin installs no login item.
Required service dependencies must be ready at execution time.
A scheduled job can run prerequisite jobs and wait for their completion.
For `service_completed_successfully`, a previous success cannot satisfy a pending or queued run due by the dependent's scheduled minute.
If an ordinary service is restarting, Compose waits for its final exit.
The `service_started` and `service_healthy` conditions can use a running peer while its next run is queued.
For `service_healthy` on a running job managed by another schedule, the dependent waits for the first health observation and while the check is starting.
If an Apple inventory read fails, Compose retries for up to five seconds and requires a fresh probe before reporting the job healthy.
An inventory retry preserves the failure count and does not restart the health check's grace period.
A replacement observer probes the running guest immediately. The old observer stops probing when it loses the lease.
An unhealthy result or a published observation that no health check is available leaves that dependency unavailable.
An unmet required condition prevents the dependent from starting. An unavailable optional dependency lets it proceed.

A scheduled run publishes its declared ports.
On a shared network, other Compose guests can resolve the running job by its generated container name.
The job does not publish its service name or service aliases.
After supervisor recovery, a running job continues to receive peer address changes.
Compose validates port declarations at registration and allocates automatic ports and ports from host ranges when the job starts.
Use `container compose port JOB TARGET` to look up a running job's published TCP endpoint.

Scheduled runs honor `tty` and `stdin_open`.
For `volumes_from`, Compose checks the planned source mounts before creating the project.
Each run reads the current container's mounts, so replacing the source also changes the next run's mounts.

Scheduled runs use the job's health check or inherit the image's health check.
Compose validates explicit health settings at registration.
Use `ps -a JOB` to see the monitored run's health.
Failed probes can mark a running job unhealthy. The process exit status determines whether Compose keeps the container.
Compose removes successful containers and keeps failed containers until the next run or project teardown.
Use `ps -a JOB` to see a retained exit status.
Use `container compose -p PROJECT logs JOB` without a Compose file to read retained scheduled output.
With an explicit Compose file, `logs JOB` rejects a job name.
Scheduled and detached runs use the [logging policy](#read-service-logs) from their definition.
Ordinary one-off runs stay out of `compose logs`.
Apple's `container logs ID` can still show native output when the Compose driver is `none`.

Repeated `up` reuses the existing schedule. Run `down` before changing a registered job.
Use `up --remove-orphans` to cancel schedules for jobs removed from a file.
Compose also removes their containers and unused project-owned anonymous volumes.
Stopping services and running `down SERVICE` leave schedules active.
Project-wide `down` cancels schedules and removes their containers, including when invoked with only `-p PROJECT`.

## Restart policies and health checks

For each managed service replica, the plugin starts a supervisor process on the Mac.
This supervisor observes `container start --attach` and runs checks while the guest is running.
It uses private files under `~/Library/Application Support/container-compose/files` for settings, health, and exit status.
Health commands can contain expanded variables. Treat the settings files as sensitive.

- `restart: "no"` disables automatic restarts.
- `restart: on-failure:2` permits two more starts after a nonzero exit. Omit the count for unlimited retries.
- `restart: always` and `restart: unless-stopped` retry after either a successful or failed exit.
- `deploy.restart_policy` can override the condition, delay, maximum attempts, and retry window.

`ps` shows `restarting` between attempts.
`wait` returns the final observed exit status after retries finish.
A health failure changes the displayed state. A process exit triggers the restart policy.
Compose also runs health checks for attached and detached one-off containers while it observes the current start.
Use `ps -a SERVICE` to see their health.
The check can come from the service, the job, or its image.
`healthcheck.disable: true` disables the check.
Compose stops probing when the run exits.
One-off commands from `run` never restart automatically.

Use `container compose stop` or `down` to cancel retries.
Stopping a guest directly with `container stop` can trigger a restart.
The supervisor checks container identity before restarting and exits when the container is removed.
While the supervisor is alive, `always` and `unless-stopped` can recover the same container after an Apple Container API server interruption.
The retry limit still applies. An interruption with an unknown guest exit status does not qualify for `on-failure`.
The plugin installs no login item or system service. A Mac restart ends the supervisor.

To resume selected existing services, run `container compose --env-file /dev/null -p PROJECT start SERVICE` for a stopped container.
For a running container that lost its supervisor, run `container compose --env-file /dev/null -p PROJECT restart SERVICE`.
Restart interrupts the guest to establish a new supervised start with fresh stdin and logs.
Run these commands without `COMPOSE_FILE` set to use the project inventory.

## Service settings

Apple runs a separate Linux VM for each container.
Compose checks runtime settings before creating containers.
A model can pass `config` with a positive `pids_limit`. The Apple runtime has no process count limit, so Compose rejects that setting at launch.
When you specify separate `ulimits` values, supply both `soft` and `hard`.

| Setting | Apple Container 1.8 behavior |
| --- | --- |
| `annotations` | Available in the configuration model. Nonempty annotations prevent service and init container creation. |
| `cpus`, `deploy.resources.limits.cpus` | Whole CPU quotas within the host's CPU count |
| `cpu_period`, `cpu_quota` | The Linux runtime uses a fixed period of 100000 microseconds and accepts quotas in whole multiples of the period |
| `cpu_count` | Number of guest virtual CPUs, at least the CPU quota and at most the host CPU count |
| `mem_limit`, `deploy.resources.limits.memory` | At least 200 MiB, specified in bytes and subject to guest page rounding |
| `pids_limit`, `deploy.resources.limits.pids` | No positive process limit |
| `memswap_limit`, `mem_swappiness` | No finite swap cap or custom swappiness |
| `cpu_shares`, `blkio_config` | No custom CPU or block I/O weight |
| `cgroup`, `ipc` | The Linux runtime accepts the private modes. Host and peer sharing are unavailable. |
| `cap_add`, `cap_drop`, `ulimits`, `shm_size`, `read_only`, `init` | Mapped to native container options |
| `group_add` | Numeric supplemental groups or names from the image's `/etc/group`, including with an explicit `user` |
| `privileged`, `devices`, `gpus`, `use_api_socket` | No equivalent for privileged execution, arbitrary devices, GPUs, or the Docker API socket |
| `security_opt` | Supports `systempaths=unconfined` and selected values that match the Linux runtime defaults, but no custom profiles |
| `umask` | The default Linux mask of `022` |
| `deploy.mode` | Warns for any nonempty mode and uses the ordinary replica count |
| `deploy.placement` | Warns for constraints, preferences, and positive `max_replicas_per_node` values and leaves replicas on the local engine |
| `labels`, `label_file` | Values can contain `=` through the Swift client, even on Apple Container 1.8.0 |
| `sysctls` | The Linux runtime accepts the [listed kernel settings](sysctls.md) before the service starts |

Apple Container 1.8's launch request has no umask field, and its bundled guest runtime does not apply an OCI umask before exec.
Setting the mask in a workload entrypoint does not set it for a later independent `container exec`.

Resolved `config`, `create`, `up`, `run`, and `scale` warn about ignored deployment settings.
Compose ignores `deploy.endpoint_mode`, `deploy.labels`, `deploy.update_config`, `deploy.rollback_config`, and `deploy.resources.reservations.cpus`.
Compose starts one replica by default. Use `scale` or `deploy.replicas` in the Compose file to set the count.
If you set both, their values must agree. The `scale` command, `create --scale`, and `up --scale` override the file.
Swarm job modes use ordinary replicas. Use [Compose jobs](#jobs) to define manual or scheduled work.
A configured service `runtime` selects an installed Apple runtime handler.
Settings verified only for Apple's Linux handler cannot be combined with arbitrary handlers.

For example, `cpu_count: 2` with `cpus: 1` exposes two virtual CPUs and limits the service to one CPU of execution time.
Group names require an ext4 image with an `/etc/group` file of at most 16 MiB.
If a requested group name is missing, Compose fails before creating the container.

## Networks and storage

The plugin creates a named network for each project by default.
It supports external networks, DNS options, `extra_hosts`, and `network_mode: none`.
Explicit DNS settings also work with `network_mode: none`.
The `bridge` and `default` modes use Apple's built-in NAT network.
Apple runs each container in a separate VM and lacks Docker host networking and shared network namespaces.
By default, the guest hostname is the first DNS label of the Apple container name.
Set `hostname` and `domainname` independently on the Linux runtime, even with `network_mode: none`.
Each value must be a valid DNS name of at most 64 bytes.
The plugin sets the kernel names and supplies `/etc/hostname` for a custom hostname unless you mount that file.
It sets `HOSTNAME` unless the image or service already defines it or the service unsets it.
A custom hostname leaves replica names and network aliases unchanged.

When merging `ipam.config`, Compose updates a pool with the same nonempty subnet and preserves the other pools.
An empty list adds no pools. Use `!reset []` to clear inherited pools.
An `!override` on one pool replaces that subnet's settings.
Docker Compose can discard distinct pools or reject an empty list during this merge.

Apple vmnet supports one private IPv4 subnet per managed network and fixes the gateway at the first usable address.
The plugin accepts that gateway explicitly and rejects custom gateways, address ranges, auxiliary addresses, and static endpoint addresses.
Apple Container 1.8 reports IPv6 allocations in inspect output but configures only IPv4 on guest interfaces.
The plugin rejects `enable_ipv6: true` and IPv6 IPAM pools. Linux can still create IPv6 link-local addresses.
Internal networks use Apple's host-only mode.
Apple Linux assigns `eth0`, `eth1`, and subsequent interfaces in attachment order.
It uses `eth0` for the default route and port forwarding.
Use `interface_name` to reserve an interface for a network.
With two networks, for example, you can request `eth1` for one and leave the other unassigned.
The plugin rejects duplicate names, names outside the available range, and interface names on custom runtimes.

The gateway must use a non-internal network when one is available.
Of those networks, one with the highest `gw_priority` must occupy `eth0`.
The plugin fills unassigned slots in order of network type, `gw_priority`, `priority`, and network key.
A service-level MAC address goes to the network with the highest `priority`, regardless of its interface name.

The bridge driver option `com.docker.network.driver.mtu` supports guest interface MTUs from 1280 to 1500 bytes.
The plugin applies it to each Compose-managed attachment for that network.
Use `com.docker.network.bridge.host_binding_ipv4` on the gateway network to set the default IPv4 address for published ports.
An explicit host address on a port takes precedence.
An endpoint can also request an interface with `driver_opts.com.docker.network.endpoint.ifname`.
If both forms specify a name, `interface_name` takes precedence.
Other Docker bridge or endpoint driver options are rejected.

The plugin updates a read-only `/etc/hosts` mount for guests on shared project networks.
Entries include service names, shared aliases, and running replica names.
Compose shortens an implicit service alias that exceeds the DNS length limit.
Set a shorter explicit alias if clients need a fixed hostname.
More than one address can match a shared alias.
Set `use_service_name_alias: false` on an attachment to omit the implicit alias there.
Use `links` for consumer-specific names or `run --use-aliases` to opt in for a one-off.
Apple reserves native qualified names until the owning guest is deleted, even when it is stopped.
An explicit `/etc/hosts` mount takes precedence over generated entries.

Use `external_links` with `CONTAINER[:ALIAS]` to resolve a running Apple container by its exact container name.
The plugin adds the alias to the requesting guest's `/etc/hosts` for each network the two guests share.
The target can be a standalone Apple container or belong to another Compose project.
Omit `ALIAS` to use the target's container name.
`external_links` requires a network attachment and conflicts with an explicit `/etc/hosts` mount.
On a shared network, a running Compose observer refreshes its guest's generated entries
after another Compose project starts, stops, removes, or replaces a peer.
Foreign service names and aliases require a verified Compose start.
Changes made outside Compose and guests without a running Compose observer may require
reconciling the consuming project.

Published TCP and UDP ports support IPv4 host addresses, automatic allocation, and ranges.
The Apple Container 1.8 Linux runtime selects the guest address using the host listener's address family.
IPv6 host publication to an IPv4 guest requires runtime support to bind on native starts and retire the listener before the guest address can be reused.
Apple's later UDP fix binds the backend socket in the selected guest address's family. The runtime still selects an IPv6 guest address for an IPv6 listener. [Apple Container PR #2603](https://github.com/apple/container/pull/2603)
The planner reserves ports across the project before startup.
It reuses existing assignments when possible and moves flexible assignments to leave room for fixed ports.
Services separated by a successful completion dependency can reuse a port after its first owner exits.
If a running consumer still owns the only available port, the plugin reports the conflict before it restarts the dependency.
The plugin groups contiguous fixed mappings to fit Apple's limit of 64 publish specifications per container.
Within one guest, Apple rejects a repeated host port and protocol even when the IPv4 host addresses differ.
A free port selected during planning can become unavailable before the guest starts.
A fixed host port or a fixed `container_name` prevents scaling above one replica.
Apple forwards published ports to the first network attachment.
See [forwarding diagnostics](troubleshooting.md#the-port-exists-but-http-fails) for host-specific failures.

### Change a managed network

With a Compose file, `down SERVICE` removes idle networks declared by that service and its dependencies.
Use `--all-resources` before `down` to include other declared networks.
External networks and networks with attached containers stay in place.

If a same-name network has changed and a container outside your selection still uses it, Compose warns and keeps the network. Selected replicas can continue using it.
To replace a same-name network with attached replicas, select all consumers and pass `--force-recreate` to `up` or `create`.
Apple Container cannot disconnect and reconnect existing guests to a replacement network. Docker Compose v5.8.1 can reconnect the original containers.
If the requested IPv4 subnet overlaps another network during preflight, Compose refuses the replacement before stopping the existing guests.

Changing a network's `name` creates a separate network. With recreation enabled, Compose replaces the selected replicas that need to move.
The old network remains available to unselected replicas.
After the last consumer migrates, Compose attempts to remove the old network if it can verify a single unused match by project and network key.
The old network must have a recorded creation date and configuration hash, and its name must be absent from the current project declarations.

### Mount volumes

Named volumes use Apple's local disk driver.
Two running guests can share a disk only when both mount it read-only.
Use a bind mount or a directory-backed local volume for concurrent writers.
For a directory-backed volume, configure `driver: local` with `driver_opts: {type: none, o: bind, device: ./data}`.
The directory must exist.
Only directory-backed volumes support `volume.subpath`.
Use long Compose syntax when a colon could separate the source, target, or options.
The Swift client preserves colons, commas, and equals signs in bind paths and in disk, tmpfs, config, and secret targets.
A long-form `volumes` entry with `type: tmpfs` accepts a byte size in `tmpfs.size`, a mode in `tmpfs.mode`, and the mount's `read_only` field.
For a service-level `tmpfs` entry, append comma-separated options after the target, as in `/cache:noatime,nr_inodes=64`.
Compose forwards access-time and sync flags in the order you list them.
Linux validates the values of `nr_inodes` and `nr_blocks`.
Bind mounts support private propagation (`rprivate`).
For binds, `consistency: consistent`, `default`, `cached`, and `delegated` all use the same Apple VirtioFS share settings.
Omitting `bind.recursive` has the same effect as setting it to `enabled`.
Compose accepts `writable` and `readonly` on writable binds and preserves the setting through `volumes_from`.
It rejects both settings on read-only binds, including a bind that becomes read-only through `volumes_from`.
It also rejects `disabled`.
Apple's share settings give Compose no control over which nested host mounts appear in the guest.
macOS does not apply Linux SELinux labels for `z` or `Z`.

When a host file grows, the first guest read through a file bind can stop at the previous file size.
The same behavior occurred with standalone Apple Container 1.8.0.
See [how to check a stale file read](troubleshooting.md#a-guest-reads-only-part-of-an-updated-file).

Compose initializes an empty volume from the files at its image mount point.
Use `volume.nocopy: true` to leave it empty.
Initialization of disk volumes uses a digest-pinned BusyBox guest with networking disabled.
An image's `VOLUME` declarations also create anonymous volumes unless another mount covers the target.
`volumes_from` inherits supported mounts from a service or a named container.
Compose blocks inheritance of bind sources that overlap its private runtime directory.
When inheriting from an existing container, Compose requires the bind source to be available on the host.
The plugin preserves anonymous volumes across recreation unless you pass `up -V`.
`down` preserves named volumes by default.
`down -v` removes project-owned volumes and eligible attached anonymous volumes.
Without `-v`, removing a retained init runner only removes unused anonymous volumes marked with that run's ID.
The service's inherited volumes and older volumes without an owner ID stay on disk.
Orphan removal leaves anonymous volumes used only by orphan containers on disk.
With a Compose file, `down -v SERVICE` keeps named volumes that other services declare, including services in inactive profiles.
In label-based mode, a matching service lets `down` recover idle project networks and, with `-v`, idle project volumes left by an interrupted teardown.
Compose keeps networks and volumes still attached to any container, including a stopped container.
External resources and host bind sources survive teardown.

### Replace a changed named volume

**Replacing a disk erases its data.** Back up any data you need before you approve replacement.
When the configuration of a managed volume changes, `up` and `create` ask before replacing it.
Answer `y` or `yes` to approve replacement. An empty answer or closed input keeps the disk.
Use `--yes` to approve replacement, including when you also pass `--no-recreate`.
For a disposable cache, set the Boolean `x-disposable: true` on the top-level volume.
Compose warns when the value is a string, including a quoted or interpolated `true`, and requires approval.
`--no-recreate` keeps the approval requirement for a disposable volume.
`--dry-run` skips the confirmation prompt. To preview a replacement that requires approval, add `--yes`.
Changing an extension alone leaves the volume and its consumers in place.

Compose checks the volume's ownership, recorded configuration, and current consumers before deletion.
Select all consumers to replace the volume.
A volume with no recorded configuration hash keeps its existing disk. `--yes` and `x-disposable` cannot authorize deletion of external volumes or volumes still used outside the selection.
A change to a named bind source requires approval and preserves both host directories.
Renaming a volume leaves the old data under its original name.
If creation fails after an approved deletion, fix the configuration and rerun the command.
The old disk contents cannot be recovered by retrying.

### Mount an image

Long-form `type: image` mounts stage a read-only, non-executable file share for the service platform.
Set `image.subpath` to a relative directory or file path, or omit it to mount the image root.
Relative symlinks in the selected path must resolve inside the image.
Compose rejects absolute symlinks in that path and follows at most 40 links.
Links inside the selected directory remain links in the guest.
A hard link can refer to content outside the selected directory within the same image.
The plugin reads the image without starting it and removes staged files with the container.
Image mounts support OCI tar, gzip, and zstd layers, including the nondistributable variants.
They also support Docker foreign tar and gzip layers available in the local image.
Apple file sharing determines ownership and permissions.
The plugin stages a separate copy when a consumer inherits an image mount.
Detached `run --rm` removes the staged files after the guest exits.

`down --rmi local` removes images built with matching project and service labels.
This includes custom tags on a labeled build.
`down --rmi all` also removes unlabelled images named by selected services, including pulled registry images.
Use `--dry-run` to see the list first.
The plugin preserves images with conflicting ownership labels and images that a remaining container still uses.
It rechecks each reference and digest before deletion.
Use `--remove-orphans` to include images from obsolete services, including in label-based mode.
With a Compose file, images for services disabled by a profile stay in place.

File-backed configs and secrets use read-only bind mounts by default.
At the same destination, an explicit volume takes precedence over a file-backed secret, and a file-backed secret takes precedence over a file-backed config.
Within either file-backed group, the last declaration for a destination wins.
Compose rejects collisions with inline or environment-backed files before launching the guest.
Inline configs, environment-backed values, and files with an explicit mode use private snapshots under `~/Library/Application Support/container-compose/files`.
The plugin removes generated files on managed container deletion.
It strips write bits and requires staged files to remain owner-readable.
Nonzero `uid` and `gid` values and external secret stores are unsupported.

Apple file sharing can let other guest users read a file even when its reported mode restricts access.
Compose warns about restricted read modes and rejects incompatible ownership requests.
Keep mutually untrusted processes in separate services.

If you mount a directory and also mount one of its files separately, make the individual file read-only.
Compose mirrors that file to avoid a conflicting file share.
Use the file in the directory mount for writes.

## Development and operations

`watch` polls local files and supports `sync`, `sync+exec`, `sync+restart`, `restart`, and `rebuild`.
Watch includes selected dependencies unless you run `up --watch --no-deps`.
Standalone `watch` starts selected services first. Use `watch --no-up` to work with existing replicas.
Stopping standalone `watch` leaves the services running.
`up --watch` requires a foreground session. Use it without `--detach`, `--wait`, or `--no-build`.
With `up --watch`, use `--exit-code-from SERVICE` to return that service's status when Compose observes its exit.
`--abort-on-container-exit` stops the project on any exit.
`--abort-on-container-failure` lets other services continue after a successful exit.
Compose keeps watching after a planned restart or rebuild and monitors the replacement.
If a service exits before the restart signal reaches it, Compose keeps the original exit status when it can observe the exit.
During a restart, press Ctrl+C twice to force a foreground shutdown without waiting for the service's grace period.
Compose cancels local watch clients and checks for starts that Apple has reported.
The Apple service or builder can finish an accepted operation after its client exits.
Check `container compose ps -a` after interrupting a start.
The loader accepts `x-develop` and `x-initialSync` as aliases for `develop` and `initial_sync` before it merges files and inherited rules.
Initial and later syncs use the rule's include and ignore patterns and the local build context's exclusions.
Dockerfile-specific ignore files take precedence over the context's `.dockerignore`.
Absolute rule filters match absolute source paths.
Leading slashes in `.dockerignore` patterns refer to the build context.
Watch skips ignored directories unless a negated pattern can include a path inside them.
The plugin excludes Git metadata and does not follow a source that becomes a symbolic link.
Initial sync copies matching regular files and creates their parent directories.
After watch starts, sync also creates new empty directories and handles a file changing into a directory or the reverse.
When a tracked file disappears, sync preserves its destination if another rule still maps a file there.
The plugin removes an obsolete directory only when it is empty.
If untracked guest files prevent replacement, Compose preserves those files and reports the failed update.
The guest needs `sh`, `mkdir`, `rm`, and `rmdir` for directory sync and deletion.
Compose skips a sync rule if its source is at or inside a bind mount's host path.
If the bind source is inside a larger watched directory, initial sync skips the bound files.
Later changes to those files can sync to a separate guest path.
Sync refuses symbolic-link destinations and ambiguous mount boundaries.
It supports filenames containing colons and writable volume or tmpfs targets on read-only guests.
For a scaled service, sync skips stopped replicas.
If stopped replicas leave a sync incomplete, Compose warns and skips the service's `sync+exec` or `sync+restart` follow-up for that batch.
A follow-up acts only on the replicas that received the change. A replacement that appears during transfer does not inherit the follow-up.
A failed rebuild is retried on a later change to the same service.
After a successful rebuild, standalone `watch` checks the previous image's project and service labels and its remaining references before cleanup.
Pass `--prune=false` to keep former images.
This cleanup applies to `watch`, not to `up --watch`.

### Build images

The default backend uses Apple Container.
It accepts local directories, Git repositories, HTTP archives or Dockerfiles, and standard input.
The plugin prepares remote input in a temporary directory and rejects archive entries that could escape it.
Only one service can consume standard input for a build.
For Git, use a fragment such as `#main:component` or query parameters such as `?branch=main&subdir=component&checksum=...`.
The branch, tag, and ref selectors must agree.
An annotated tag can match its tag object or the referenced commit.

For an SSH Git build context in a local project, Compose uses `SSH_AUTH_SOCK` from its process environment to check out the repository on the Mac.
The SSH host key must already be trusted.
Projects that load a Git or OCI Compose file, including through `include` or `extends`, still require `build.ssh: [default]` or `build --ssh default` for an SSH Git build context.
Compose checks out submodules without forwarding Git credentials.

Native builds support build arguments, labels, secrets, inline Dockerfiles, tags, platforms, and targets.
To use `RUN --mount=type=ssh` in an Apple build, request the default agent with `build.ssh: [default]` or `build --ssh default`.
Only this explicit request forwards the agent to the Apple builder.
Apple Container 1.8.0 selects the socket when it starts the builder. A running builder with SSH already enabled can keep the previous socket after `SSH_AUTH_SOCK` changes.
Select a named Buildx builder to use an explicit socket path or a named SSH identity.
Omit `build.network` or set it to `default` for Apple builds.
To request another build network, select a named Buildx builder.
Choose `--builder default` to select Apple explicitly.
Use `--provenance=false` and `--sbom=false` to disable attestations on this backend.

List cache destinations under `build.cache_to`.
Use `type=inline` or set the build argument `BUILDKIT_INLINE_CACHE=1` to embed cache records in each platform's image configuration.
For a single platform, you can also export to one or more registries.
Use a repository or tag, or `type=registry,ref=REGISTRY/REPOSITORY:TAG` with optional BuildKit attributes such as `mode=max`.
Choose a cache tag distinct from the image's push destination.
The registry must accept anonymous cache pushes from the Apple builder VM.

Apple Container 1.8.0 accepts `--cache-in`. Its bundled build shim omits cache imports from the BuildKit solve request.
Compose rejects nonempty `build.cache_from` on the Apple backend.
Use a named Buildx builder for cache imports, authenticated cache registries, other cache exporters, or multi-platform registry exports.

For a standalone `build` with multiple `build.platforms`, the Apple backend builds each platform separately and combines the manifests into one OCI image index.
This avoids a concurrent map access failure in Apple's builder shim 0.13.3.
Compose verifies the imported index before assigning the requested tags.
If a platform build fails, existing tags still point to their previous images.
Compose removes temporary build tags on success and failure.

Pass `build --builder NAME` to select an existing Docker Buildx builder.
When the flag is absent or empty, `build` reads `BUILDX_BUILDER` from the process environment.
Commands that build images during startup, such as `create`, `up`, and `run`, also use this environment setting.
`watch` uses the same builder to check and run rebuilds.
Both `watch` and `up --watch` pass the selected progress mode to Buildx. JSON progress selects Buildx's `rawjson` format.
Export `BUILDX_BUILDER` in the shell to set the process environment.
`BUILDX_BUILDER=default` selects Apple Container, as does an unset or empty value.
`build --builder default` overrides the environment.
The named builder path requires the Docker CLI, Buildx, and access to that builder.
Compose resolves a relative `DOCKER_CONFIG` against the directory where you invoke it, even when the project directory differs.
Buildx supports linked service contexts, additional local contexts, caches, attestations, and `--check`.
Named Buildx builds use the proxy defaults in Docker's configuration. Explicit build arguments take precedence.
`build --print` omits these defaults.
Use `build --quiet` or pass `--quiet-build` to `up` or `run` to suppress normal builder output.
Buildx accepts named SSH identities, including multiple key paths separated by commas.
Relative paths in an included file resolve against that file's project directory.
An explicit `--ssh` replaces the corresponding identity during execution.
Use `--provenance` and `--sbom` to enable, disable, or configure the respective Buildx attestations.
The plugin imports OCI output into Apple's image store and applies the requested tags.
A check alone does not import an image.
Allow space for temporary OCI archives.
Do not send build secrets or source files to a builder you do not trust.

`build --print` renders the Bake plan without starting a builder.
It takes the plan's attestations from the Compose file, as Docker Compose v5.8.1 does.
The builder and attestation flags only affect execution.

For standalone builds, `DOCKER_DEFAULT_PLATFORM` applies to services enabled before you name a target.
To apply the default to a service in an inactive profile, enable the profile with `--profile`.
A startup build uses the service's launch platform when one is set.
If the service also lists `build.platforms`, the list must include that platform.
Without a launch platform, a startup build uses a single listed platform or lets the builder choose its default.
For a shared image, Compose also keeps the listed platforms that selected consumers require.
Use a standalone `build` to build every listed platform.

### Pull images

`pull`, `create`, and `up` prepare the selected services' images, including images for `pre_start` steps and image mounts.
The plugin shares a pull across matching image and platform requests.
An explicit platform and an unspecified platform count as separate requests.
The plugin uses the consuming service's platform for a mounted image, including the effective platform of a `pre_start` step that mounts an image.
If the service omits `platform`, Compose checks `DOCKER_DEFAULT_PLATFORM` and then `CONTAINER_DEFAULT_PLATFORM`.
Docker Compose v5.8.1 requests the project default for dependent image pulls.
A selected build can supply another service's image when it produces the required platform.
With `--no-build`, that image must already exist or be available to pull.

For `daily`, `weekly`, and `every_<duration>`, the plugin records successful pulls by image reference, platform, and digest.
Apple Container exposes no last-pull timestamp, so the first use of an unknown or changed image triggers a refresh.
An explicit `pull` refreshes a scheduled image immediately.
Without a declared policy, `pull` refreshes tags and `up` and `create` reuse a usable local image.
`pull --policy missing` and `pull_policy: missing` on an explicit `pull` still refresh `latest`, including an untagged image reference.
During `up` or `create`, `missing` reuses a usable local `latest` image.
On `up` and `create`, `--pull` accepts `always`, `missing`, `if_not_present`, `never`, and `build`.
`if_not_present` means `missing`.
For a forced build, Compose pulls missing initialization and mount images.
If the manifest behind a mounted tag changes, `up` recreates the consumer once to refresh the staged files.

### Push images

`push` transfers the service image and its `build.tags` for selected services with both `build` and `image`.
`build --push` uses the same transfer path after Apple's builder or a named Buildx builder has loaded the new images into the Apple store.
Compose selects an exact local tag and uses Apple's default registry to qualify an unqualified tag.
It sends each tag to its own registry repository.

```sh
container compose --parallel 2 push web worker
```

Compose transfers the full image index by digest, including nested indexes, manifests, and their blobs.
Compose can fetch a missing manifest by digest from the destination repository and reuse blobs already in that repository.
If a required manifest or distributable blob is missing from both the local store and the destination repository, the push fails before changing the tag.
Compose preserves OCI nondistributable and Docker foreign layer descriptors and their download URLs without uploading the layer bytes.
If the registry requires a missing layer, the push fails and preserves the previous tag.
`push --ignore-missing` skips a tag only when the Apple image store confirms that the tag is absent.
An unreadable local image or an inconsistent store listing still fails the push.
With `--parallel 1`, Compose pushes the primary tag before it reports a missing additional tag.
The deprecated `--ignore-push-failures` warns on failed pushes and continues.
With `--progress json`, layer progress uses the requested tag as `parent_id`.

### Read service logs

Use `logs --timestamps` or `up --timestamps` to show when Compose received each line.
Use `logs --since 10m --until 1m SERVICE` to read a time window.
The plugin applies `--tail` before filtering by time.
A negative or nonnumeric tail count selects the full history.
`logs --follow` tracks retries, manual restarts, replacements, and new replicas of the selected services.
For a stopped Compose replica, `logs --follow` reads available history and waits for the next start or removal.
For a start outside Compose, it follows the native stream until that instance stops or changes.
When inventory shows a same-name replacement, Compose can read its retained output and follow its live stream if it is still running.
Without `--index`, an empty initial selection returns immediately.
Use `--index` with one service to follow only that replica.
Press Ctrl+C to end the follower.

Compose keeps managed output on the Mac.
The `json-file` and `local` logging drivers accept `max-size`, `max-file`, and `compress`.
The default `json-file` policy has no size limit.
The `local` policy defaults to five files of 20 MiB each with compression.
Both drivers use blocking writes by default.
For `mode: non-blocking`, `max-buffer-size` defaults to 1 MiB.
The queue drops whole lines when full and drains accepted lines at shutdown.
An empty queue can accept one line up to the larger of 16 KiB and the configured size.
The plugin rejects explicit negative sizes and sizes outside the supported integer range.

Use `labels`, `labels-regex`, `env`, `env-regex`, and `tag` to save selected metadata with managed output.
The plugin reads those values at each start and keeps ordinary `logs` output free of metadata.
Avoid selecting credentials or embedding sensitive command arguments in a tag.
Use `logging.driver: none` to disable log replay.
Apple's own logs and a running process's live output can still exist.

When replaying logs with timestamps or time bounds, Compose skips replicas that have never started.
After the Apple API service restarts, a stopped container can retain its log and lose its start date.
Plain `logs` and `logs --tail` still show that output.
Compose checks for retained output before deciding whether it can skip the replica for a time filter.
Apple does not supply timestamps for output that Compose never observed.
Use ordinary `logs` for available native output from an independently started guest.
The plugin cannot reconstruct precise time bounds or missed lines for an unobserved start.
