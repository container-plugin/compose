# Verify Apple Container Compose

Run the checks from the repository root.
Start with the Swift and packaging tests.
The Docker comparisons need the Docker CLI. The unpinned targets use its installed Compose plugin.
Start Apple Container for the native tests and checks that dispatch the installed plugin through `container compose`.

## Pull request and full verification

GitHub Actions checks the test merge commit for each pull request and the changed range for pushes to `main`. Changes limited to `README.md`, `CONTRIBUTING.md`, Markdown under `docs/`, and Dependabot configuration run Git whitespace and configuration checks on Linux. Swift test changes also run lint, the parallel Swift Testing suite, and the fixture and comparator lifetime checks. Other changes and pushes without a provable base also validate the release archive and exercise that exact archive against the HTTPS OCI registry fixtures.

Lint, the Swift test build, and the release package run independently when applicable. Two Swift jobs share the debug products from that build and run `LifecycleTests` and the remaining suites in parallel. The remaining-suites job also checks fixture and comparator lifetimes. The `verify` job reports whether all applicable jobs passed. Only new commits on the same pull request cancel its superseded workflow runs.

Select **Run workflow** for **CI** in GitHub Actions to run full verification and the pinned Compose comparison. The independent reference job uses the three source revisions recorded in the comparator and prints the reference CLI version, fixture revisions, and counts for each mode. Run `make compare-pinned` for the same comparison locally.

### Verify the Apple guest

For a runtime change, install the tested package on a disposable Apple silicon Mac with Apple Container and run the relevant [native checks](#exercise-apple-container). Record the client and server versions, the package revision, and the fixture result in the pull request. Check both the observable guest behavior and the final inventory.

For builder changes, run the named [Buildx check](#exercise-apple-container) with its disposable backend. The hosted macOS CI runner lacks the nested virtualization required to start an Apple Container guest. Use the native smoke commands on the dedicated Mac for guest exit status, filesystem, and connectivity evidence.

## Swift and packaging

Install the [build tools](installation.md#build-and-install), Python 3 and ShellCheck, then run the following commands.

```sh
make check
swift test --filter LifecycleTests
```

`make check` runs strict Swift formatting checks, ShellCheck, Swift Testing, the fixture cleanup check, the comparator lifetime test, and the release package tests.
The Swift suites exercise parsing and invoke the executable with a temporary `container` command on `PATH`.
They check the exact arguments, exit codes, and mutations that the plugin requests.
The second command shows how to rerun a single suite.
Use `swift test --filter 'InventoryOperationsCLITests|OperationsCLITests|NativeLogFollowTests'` to check inventory selection, output formats, and native log following.
The tests cover invalid Compose files, removed service definitions, stopped replicas, and follower cleanup on exit, error, or interruption.
Use `swift test --filter 'streamingStatsFollowsRunningContainersThroughEmptyPolls|statsWhenAContainerDisappearsBeforeSampling'` to check streaming through empty polls and sampling during replica changes.
Use `swift test --filter stopsBySignalWithTheSavedServiceGracePeriod` to check saved grace periods and explicit timeout overrides.
Use `swift test --filter 'concurrentRemoval|lifecycleFailureNeedsConfirmedRemoval|restartObservesExternalCompletion|removalDuringSignalBasedStop'` to check removal during a lifecycle command.
The tests remove one replica during a stop, start, or delete request and check the other replica, staged files, JSON progress, and hooks.
They also check failed requests, same-name replacements, unavailable inventory, and explicit starts and recreations.
Use `swift test --filter attachedAutoRemovalWithdrawsForeignAliases` to check a short-lived `run --rm --use-aliases` guest.
The consumer must drop the alias even when the launcher misses the running state.
Use `swift test --filter preservesRunStatusWhenAnonymousVolumeInventoryFails` for `run --rm` cleanup after guest exits 0 and 23.
After a failed `volume list`, Compose must check both inventories again. A new attachment or a persistent read failure must leave the volume intact.
Use `swift test --filter 'scheduledJobWithdrawsForeignHostname|restartingScheduleWithdrawsForeignHostname|waitReturnsScheduledExitDuringTerminalHostRefresh'` to check scheduled jobs.
Use `swift test --filter 'waitKeepsAnExitAcrossQueuedReplacementAndCleanup|waitTracksAPrerequisiteOwnedByAScheduledJob|resumedScheduleUsesPrerequisiteAlreadyExitedSuccessfully'` to check exit reporting after cleanup and supervisor recovery.
The consumer must drop a stopped guest's name even if the attachment is still open or the scheduler missed the start or exit.
The waiter must receive exit code 17 when the host refresh delays the result.
Use `swift test --filter psAndStatsUseDockerConfigFormats` to check Docker CLI format preferences and command-line overrides.

Use these focused checks to verify launch defaults, resource planning, output files, and schedule recovery.

```sh
swift test --filter 'LaunchProxyTests|scheduledJobUsesDockerConfigFromRegistration'
swift test --filter 'InheritedEntrypointCLITests|appliesOrdinaryBindMountsWithExplicitDefaultOrCompatibilityOptions'
swift test --filter 'allResourcesConvergesWithoutActiveServices|upWithoutStartIgnoresAttachmentSelection'
swift test --filter 'configWritesThroughAnExplicitOutputPath|configRejectsSpecialOutputWithoutReplacingIt|configReportsAnUnwritableOutputWithoutReplacingIt|configDoesNotCreateMissingOutputParents'
swift test --filter 'queuedScheduleRecoversAfterDeletingItsPriorRun|rejectedQueuedLaunchKeepsThePriorJob|replacementDuringQueuedRetirementKeepsThePriorVolume|acceptedQueuedScheduleDoesNotRepeatARejectedCreateAfterRestart|restartedQueuedScheduleRetainsCompletedPrerequisite|scheduledJobUsesLiveHealthOfAnotherSchedule|resumedScheduleRestoresHealthObservationWithoutAnotherFire'
```

The schedule cases cover prior-run retirement, recovery of a pending fire, an already accepted create, completed prerequisites, and health observations across independent schedules.
The output cases cover links, mode and inode preservation, permission errors, and special files.

Run `make test` to run the Swift suites, fixture cleanup check, and comparator lifetime test.
Use `make test-compare-lifetime` to run the lifetime test by itself.
A local Docker stub starts a child and a grandchild with a loopback listener during the comparator's version check.
The test repeats a successful Docker version check and exercises a nonzero exit, SIGINT, SIGTERM, and a timeout.
Each case requires the Docker stub and its descendants to exit, the listener to become available, and an unrelated helper to stay alive.
All cases share one temporary root and check for leftover files after each invocation.
To repeat only the cleanup check, run `scripts/test-fixture-cleanup.sh` after a debug `swift test`.
The provider test exercises successful startup, a failed hook, cancellation of a foreground client, and removal of the working directory without a teardown signal.
Each case checks that the supervisor, observer, launcher, and listener exit, the loopback port becomes available, and an unrelated process stays alive.
A separate provider test runs the standard FIFO reader without a listener and removes its directory with and without a teardown signal.
The lifecycle test covers attached readers waiting for the first start, a runtime reset, a replica exit, or log input.
It checks both explicit fixture teardown and removal of the fixture directory without a teardown signal.
The provider and lifecycle tests also check that `stop` and the lifecycle fixture's `kill` return when a FIFO has lost its reader.
The same check covers inventory, replica startup, and attached log writers after the receiving process exits.
The foreground test sends SIGINT or SIGTERM during startup and SIGINT during a long health check.
It checks the child and grandchild processes, rebinds their listening port, and verifies that a separate helper and service survive.
Two additional tests check that the host attachment exits if Compose cannot save startup metadata or a completion wait times out.
The timeout test checks that the guest keeps running.
The native output tests cover `attach`, plain `logs`, `logs --follow`, and follow with a time limit.
They verify that child and grandchild processes exit, the loopback port becomes available, and an unrelated helper survives.
The tests exercise each command on success, nonzero exit, SIGINT, and SIGTERM.
`nativeLogReadersReleaseTheirDescendantsOnConcurrentExit` pauses the client, queues SIGINT or SIGTERM, and lets the native log reader exit successfully before resuming the client.
Plain `logs`, `logs --follow`, and `attach --no-stdin --sig-proxy=false` must return 130 or 143 rather than the reader's status.
The native follow tests also cover a same-name replacement that has already exited, a replacement that never started, and handoff between running instances. The handoff checks that both reader process trees exit on normal stop or SIGINT.
The same checks cover SIGINT and SIGTERM during the first inventory read for `wait --down-project` and `attach`.
Both commands leave the project intact when interrupted at that point.
The `run --rm` and `pre_start` cases also check removal of the temporary guest and its staged files.
The `pre_start` cases confirm that only a successful step starts the service.
They check delayed creation, same-name replacement, and teardown with an inherited anonymous volume.
The init launcher exits while its child and grandchild still hold a listening socket.
The test checks that both processes exit, the socket can be rebound, and an unrelated process survives.
Other tests interrupt volume creation and cancel a runner before Apple writes its container ID.
The hook tests block standard output during cancellation and check every byte delivered to a slow reader in text and JSON modes.
Use `swift test --filter 'initFailureReportsBoundedOutputWithoutReadingInput|failedHookPrefersRecentDiagnosticsOverLaterStandardOutput|failedHookReportsTheEndOfAnOversizedLine'` to check hook diagnostics, truncation, and stdin isolation.
The watch tests interrupt startup, inventory, sync, rebuild, replacement starts, and image cleanup.
They also force a shutdown during a restart and check the original exit status when a service finishes before the restart signal arrives.

The [fixture cleanup script](../scripts/test-fixture-cleanup.sh) runs the selected tests three times with `swift test --skip-build`.
It uses Python 3 and macOS process APIs to clean up each Swift command's private session, including helpers in separate process groups within that session.
Each run uses a fresh temporary directory and checks that it is empty after removing SwiftPM's empty locks and directory markers.
After each run, the script compares the paths, types, sizes, and symlink targets in the debug products directory with the initial inventory.

`make test-package` builds `.build/container-compose.tar.gz` and validates a temporary installation.
It checks the resource bundles, Swift libraries, notices, and plugin metadata.
It also tests a restrictive build umask, failed upgrades, simultaneous upgrades, and repeated removal.
The test checks that the installer refuses unmanaged plugin directories and symbolic links in staged resources.
These checks leave the installed plugin alone.

## Compare with Docker Compose

Run `make compare-all` to check command and option names, local fixtures, and 26 comparisons on each upstream input with your installed Docker Compose.
The comparisons require the three checkouts listed below.
To compare with the Docker Compose revision that supplied the fixtures, install Go and run `make compare-pinned`.
The [pinned comparison script](../scripts/compare-pinned.sh) exports that revision, builds a temporary Docker CLI plugin, and checks its version before running the comparisons.
It needs the Go modules for that revision and a Docker CLI that can run Buildx.
If Buildx is outside your Docker configuration directory, set `DOCKER_PLUGIN_DIR` to the directory that contains `docker-buildx`.
The script removes its temporary source, Docker configuration, and plugin on exit.
Go can retain modules and compiled packages in its normal caches.

Set `COMPOSE_COMPARE_JOBS` to a positive integer to limit concurrent comparisons.
The pinned script defaults to two workers and uses the same limit for the Go build.
The other comparison targets default to the number of active processors.
Use individual targets to run a subset of checks.

```sh
docker compose version
make compare-cli
make compare
make compare-upstream
make test-compare-fds
make compare-loader
make compare-examples
make compare-modes
make compare-loader-modes
make compare-hashes
make compare-listings
make compare-extra
make compare-yaml
```

`make test-compare-fds` runs the upstream JSON comparison with two workers and a limit of 128 open files per process.
The input set exceeds that limit if the comparison tool keeps each completed command's output files open.
The limit applies to the comparator and the commands it launches.
The target uses the pinned fixture export from `DOCKER_COMPOSE_CHECKOUT` and your installed Docker Compose plugin.

`make compare-cli` compares the release executable's help with Docker Compose.
It checks global flags and each shared command's usage, aliases, long options, and short flags.
It also requires an explanation for each option in the plugin's help.
It fails if a command listed in Docker Compose's root help is missing.
The pinned reference lists 35 commands. Its root help omits the experimental `alpha` group.
The script also checks `bridge convert`, `bridge transformations`, and the `create`, `list`, and `ls` subcommands.
Run `scripts/compare-cli.sh` without arguments to check the installed plugin instead.
Matching help text cannot establish that Apple supports every option value or behavior.

`make compare` checks the default YAML and explicit JSON output for the [local fixtures](../Tests/Fixtures/Comparison).
It covers discovery, dotenv precedence, file merging, profiles, local includes, service and job inheritance, triggers, and invalid input.
The [selection fixture](../Tests/Fixtures/Comparison/selection/compose.yaml) checks fixed container names and dependency cycles with and without consistency checks.
The [validation fixture](../Tests/Fixtures/Comparison/validation/compose.yaml) also checks the selected model when an optional dependency has an inactive profile.
The [environment fixture](../Tests/Fixtures/Comparison/environment/compose.yaml) combines an included service, an initialization step and a manual job.
Four cases cover default loading, uninterpolated declarations, relative file paths and bare names with normalization disabled.
Four cases use pre-pinned image references to compare digest resolution and lock files with and without interpolation. These checks need no registry access.
The other targets export tracked fixtures from local Git repositories at the revisions in [the comparison tool](../Sources/ComposeCompare/main.swift).
You can use any checkout that contains those commits.
The script leaves its current branch and working tree alone.

| Make variable | Default checkout | Fixture source |
| --- | --- | --- |
| `DOCKER_COMPOSE_CHECKOUT` | `~/Projects/github.com/docker/compose` | Docker Compose [test data](https://github.com/docker/compose/tree/051fa5e1c71ba3e3e97d99b890c2620ef40b4f0c/internal/e2e/testdata) and [fixtures](https://github.com/docker/compose/tree/051fa5e1c71ba3e3e97d99b890c2620ef40b4f0c/internal/e2e/fixtures) |
| `COMPOSE_GO_CHECKOUT` | `~/Projects/github.com/compose-spec/compose-go` | [Compose Go CLI](https://github.com/compose-spec/compose-go/tree/24017bbea108de82082eaf7957341bc2c2c776cc/cli/testdata) and [loader](https://github.com/compose-spec/compose-go/tree/24017bbea108de82082eaf7957341bc2c2c776cc/loader/testdata) test data |
| `COMPOSE_SPEC_CHECKOUT` | `~/Projects/github.com/compose-spec/compose-spec` | [Compose Specification](https://github.com/compose-spec/compose-spec/tree/2109aa20513b6aa60c40c994b7b1496911734187) examples |

For a different checkout, use `make compare-upstream DOCKER_COMPOSE_CHECKOUT="$HOME/src/compose"` or `make compare-loader COMPOSE_GO_CHECKOUT="$HOME/src/compose-go"`.

The script runs both executables with the same project name and isolated environment.
It points the Docker client at an unused socket and never starts services.
It parses JSON with Foundation and YAML with Yams, sorts object keys, and replaces the temporary fixture root with a common path.
Array order and scalar types still matter.
The comparison runs each test data file as the main Compose file.
It also reads Docker Compose fixtures with a top-level `services` or `jobs` key.

`make compare-examples` reads YAML blocks in the specification and raw strings in the [Compose Go tests](https://github.com/compose-spec/compose-go/tree/24017bbea108de82082eaf7957341bc2c2c776cc).
It selects blocks with a top-level `services` or `jobs` key and excludes the combined `spec.md`, its header, OCI references, and remote includes and inheritance.
The inline collection covers the CLI, loader, paths, schema, transforms, types, and validation.
It also runs 62 [override cases](https://github.com/compose-spec/compose-go/tree/24017bbea108de82082eaf7957341bc2c2c776cc/override) with the base and override files together.
Each example runs in its own directory without other files or values supplied by the Go test.
Shared rejections include incomplete examples. A mode fails if both clients reject every input.

| Result | Meaning |
| --- | --- |
| `match` | Both commands succeeded with matching output after the documented normalization. |
| `no-build` | Both `build --print` commands succeeded without producing a plan. |
| `both-reject` | Both exited with status 1, a diagnostic, and empty standard output. Local negative cases also require a shared diagnostic marker. |
| `secret-omitted` | Docker included a resolved secret in `x-#value` with `--no-interpolate`. The Swift output omitted it and matched in every other field. |
| `named-network` | Docker misread `x-network` in [TestXService](https://github.com/compose-spec/compose-go/blob/24017bbea108de82082eaf7957341bc2c2c776cc/loader/loader_test.go#L2334). The plugin preserved the name and passed the comparison with a renamed network. |
| Other results | A different model, a one-sided rejection, a crash, a timeout, or a harness error fails the target. |

For `named-network`, the tool checks Docker's specific `#extensions` error or its incorrect network entry with `--no-consistency`.
It runs Docker again with the network renamed to `test-network` and restores the original name before comparing output.
For `--hash`, it checks a separate expected hash for each name.

The two mode targets repeat the comparison for `--no-interpolate`, `--no-normalize`, `--no-env-resolution`, `--no-path-resolution`, and `--no-consistency` separately.
`make compare-yaml` checks the default YAML rendering and those same five loading options on all four collections.
It compares the parsed documents, so indentation and quoting can differ when they preserve the value and type.
`config` includes generated job names in YAML, as Docker Compose does.
See the [job name limitation](compatibility.md#project-loading) before you use that output as a Compose file.
`make compare-hashes` compares the exact output of `config --hash '*'` for both upstream collections.
It uses the same working directory for each pair of commands because absolute paths contribute to the hashes.
`make compare-listings` checks `--services`, `--images`, `--networks`, `--volumes`, `--profiles` and `--models`.
It sorts each output before comparison because Docker can print independent entries in different orders.
Duplicate entries still count. The Swift tests check dependency order separately.
`make compare-extra` runs seven checks on all four input collections.
It compares `config --variables`, `config --environment`, and `config --quiet`.
It also renders JSON with `--profile '*'`, `--all-resources`, and `--compatibility` separately.
The last check compares the Bake plans from `build --print`.

Quiet validation must produce empty standard output.
The environment comparison excludes three values injected by Docker CLI dispatch and macOS Foundation.
The Bake comparison verifies each client's version label and substitutes a common value for it.
It sorts the default target list and the ulimits list because Docker can emit those entries in different orders.
The checks compare the other fields, including image tags and build arguments.

To run the same checks on the specification and inline examples, use the following commands.

```sh
binary="$(swift build -c release --show-bin-path)/compose"
for source in --spec --inline; do
    for mode in --modes --hashes --listings; do
        scripts/compare.sh "$binary" "$source" "$mode" || exit 1
    done
done
```

### Check the installed executable

After `make install`, compare the installed executable with the release build and check plugin discovery.
If you set `PLUGIN_DIR` or installed under a different prefix, use that path for `plugin`.

```sh
plugin="$(dirname "$(dirname "$(command -v container)")")/libexec/container-plugins/compose/bin/compose"
cmp "$(swift build -c release --show-bin-path)/compose" "$plugin" || exit 1
scripts/compare-cli.sh || exit 1
scripts/compare.sh "$plugin" || exit 1
for source in --upstream --loader --spec --inline; do
    scripts/compare.sh "$plugin" "$source" --all || exit 1
done
```

`scripts/compare-cli.sh` invokes `container compose` through Apple Container.
The other commands run the installed executable directly with an isolated environment.
For a focused check of YAML rendering or service hashes, replace `--all` with `--yaml` or `--hashes`.

An output match covers model loading only.
See [runtime compatibility](compatibility.md#service-lifecycle) before starting a project.

### Reference results

The packaged executable produced these results on Apple silicon against Docker Compose `v5.8.1-84-g051fa5e1c`.
Use `make compare-pinned` to run the comparison against the pinned reference revision.
The 1,073 inputs include 343 Docker Compose files, 51 Compose Go files, 96 specification examples, and 583 inline examples and override pairs.
Each executable ran all 26 modes for 27,898 outcomes.

| Check | Matching output | Both rejected | No build plan | Secret omitted | Named network |
| --- | ---: | ---: | ---: | ---: | ---: |
| Default JSON | 695 | 377 | 0 | 0 | 1 |
| Five JSON loading options | 3,920 | 1,439 | 0 | 2 | 4 |
| Default YAML | 695 | 377 | 0 | 0 | 1 |
| Five YAML loading options | 3,920 | 1,439 | 0 | 2 | 4 |
| Service hashes | 695 | 377 | 0 | 0 | 1 |
| Six resource listings | 4,202 | 2,230 | 0 | 0 | 6 |
| Variable declarations | 987 | 86 | 0 | 0 | 0 |
| Interpolation environment | 695 | 377 | 0 | 0 | 1 |
| Quiet validation | 695 | 377 | 0 | 0 | 1 |
| All profiles | 694 | 378 | 0 | 0 | 1 |
| All resources | 695 | 377 | 0 | 0 | 1 |
| Compatibility mode | 691 | 381 | 0 | 0 | 1 |
| Bake plans | 117 | 369 | 586 | 0 | 1 |
| **Total** | 18,701 | 8,584 | 586 | 4 | 23 |

The four omissions came from `TestSecretFromEnv` and `TestSecretFromInclude` under `--no-interpolate` in each format.
The 23 named network cases came from `TestXService`.
The packaged executable and the release binary were byte-identical.
The run recorded zero unexplained differences, one-sided rejections, or comparator errors.
The separate local suite had 24 matches and 19 shared rejections in each format.
See the [package verification checkpoint](https://github.com/container-plugin/compose/issues/4#issuecomment-8141266050) for the recorded run and the [compatibility milestone](https://github.com/container-plugin/compose/milestone/2) for open runtime issues.

The hosted `make compare-pinned` run at `d262eef` also included 86 local fixture outcomes.
It completed 27,984 comparisons with 18,749 matches, 8,622 shared rejections, and 586 cases without a build plan.
It recorded the same 27 documented differences and zero unexplained differences, one-sided rejections, or comparator errors. [Hosted comparison log](https://github.com/container-plugin/compose/actions/runs/52438570352/job/162229485041)

## Check registry transport without a guest

Run `make smoke-oci-transport` with Python 3, the Docker CLI, and Docker Compose installed.
If Docker cannot discover its Compose plugin, set `DOCKER_PLUGIN_DIR` to the directory containing `docker-compose`.
The [transport test](../scripts/smoke-oci-transport.py) starts a temporary HTTP registry on Mac loopback and uses a private Docker configuration.
It checks OCI 1.1, explicit version selection, and automatic fallback on a manifest response, including HTTP 422 and 429.
It distinguishes manifest rejections from authorization and token endpoint failures.
The test checks that digest resolution precedes publication, that the Compose tag precedes application image copies, and that a failed copy leaves the Compose tag in place.
It also checks digest-based transfer of a nested image index and compares registry digest resolution with a stale local tag.
It verifies that explicit include environment files take precedence over implicit dotenv files.
No Docker daemon, Apple guest, or real registry credentials are required.

The make target runs the HTTP checks and the isolated HTTPS checks as separate invocations.
The HTTPS fixture supplies registry credentials through the environment and checks that an unrelated CA fails before credentials reach the registry.
The fallback index cases check malformed media types, duplicate detection, and preservation of existing descriptors with embedded OCI data.
The fixture leaves Keychain login and credentials for external registries untested.

Run `make smoke-image-push` to check service image pushes separately.
The [image push test](../scripts/smoke-image-push.py) uses a private HTTPS registry and a stub for the Apple image store.
CI runs the HTTPS project transport and image push checks against the packaged executable.
Set `binary` to the absolute path of the executable under test. Use the scripts directly to select a case or reuse that executable.

```sh
python3 -B scripts/smoke-oci-transport.py --https-only "$binary"
python3 -B scripts/smoke-image-push.py --compose "$binary"
python3 -B scripts/smoke-image-push.py --compose "$binary" --case parallel-refill
python3 -B scripts/smoke-image-push.py --compose "$binary" --case missing-alias-serial
python3 -B scripts/smoke-image-push.py --compose "$binary" --case build-push
```

The `parallel-refill` invocation limits push concurrency to two. It holds one upload open and checks that the third upload finishes before the held upload proceeds.
The test checks each uploaded tag and its image contents.
The `missing-alias-serial` case checks that a missing additional tag leaves the first tag published with `--parallel 1`.
The `build-push` case simulates both builders and verifies the primary tag, aliases, and image contents in the registry.

## Exercise Apple Container

Use an Apple silicon Mac with macOS 26 or later, Apple Container 1.8, Python 3, `curl`, `jq`, and a `timeout` command that supports `-k`.
Allow registry access for uncached images, digest-pinned helpers, and the Apple builder.
Some tests use `pull_policy: never`, so cache their base images before the run.
Follow the [installation guide](installation.md#build-and-install) and verify plugin discovery before running the tests.

```sh
container image pull alpine:3.22
container image pull alpine:3.23
container image pull busybox:1.37.0
make smoke
make smoke-build
make smoke-oci
make smoke-digests
```

The native scripts invoke the installed plugin through `container compose`.
`make smoke` includes the model test with a stand-in helper.
Run `scripts/smoke-models.sh --endpoint URL` to check an existing local model endpoint from a guest.
Use a guest-accessible base URL that serves an unauthenticated `/models` request.
This checks endpoint access without running inference.
Repeat the installation after changing Swift code.
Each test generates a project name and removes its containers and storage on exit.
The runtime can retain the base images and builder cache.
The build, Bridge and OCI tests can start Apple's shared builder.
Check `container builder status` before and after the test, and stop it with `container builder stop` if you started it for this check.

The build-source test compares HTTP, Git, and stdin builds with Docker when a local engine has a running integrated Buildx builder.
It uses `DOCKER_HOST`, then the endpoint for an explicit `DOCKER_CONTEXT`, then the Docker Desktop socket in your home directory.
The test skips remote endpoints. It does not try another socket if the selected engine is unavailable.
Set `COMPOSE_SMOKE_DOCKER_ID` to the expected engine ID to check it before Docker builds and cleanup.

For the optional Buildx check, choose a trusted existing builder from `docker buildx ls`.
Run `make smoke-buildx BUILDER=NAME` with its name.
The test needs `jq`, Python 3, and a builder that can export a multi-platform OCI archive.
If the builder uses the `docker` driver, select its Docker context for the test.
For example, run `DOCKER_CONTEXT=desktop-linux make smoke-buildx BUILDER=desktop-linux` for Docker Desktop's context builder.
It leaves the selected builder in place.

### Service and project checks

`make smoke` runs these scripts in order.

| Script | Evidence |
| --- | --- |
| [smoke.sh](../scripts/smoke.sh) | Dry run, conflicting writers, health ordering, guest HTTP, alias isolation, published port metadata, selective recreation, persistence, scaling, exit codes, and repeated cleanup |
| [smoke-native.sh](../scripts/smoke-native.sh) | CPU quota and count, supplemental groups, hostname, label values, environment overrides, hooks, and paths with delimiters |
| [smoke-files.sh](../scripts/smoke-files.sh) | Inline and included environment-backed configs, secret rotation, anonymous storage, hooks, watch sync, manual job files created after startup and optional prerequisites in inactive profiles |
| [smoke-oneoff.sh](../scripts/smoke-oneoff.sh) | Detached input, pipe EOF, separate output streams, live health transitions, hooks, anonymous volume cleanup after attached exit 23, and name reuse |
| [smoke-launch-proxy.sh](../scripts/smoke-launch-proxy.sh) | Proxy defaults in created, attached, and detached guests, exact output bytes, exit status, and cleanup |
| [smoke-shared-volumes.sh](../scripts/smoke-shared-volumes.sh) | Volume renewal and inheritance of staged files |
| [smoke-reconcile.sh](../scripts/smoke-reconcile.sh) | Volume replacement approval, named bind data, and network changes with selected consumers |
| [smoke-volume-init.sh](../scripts/smoke-volume-init.sh) | Empty volumes, `nocopy`, recreation, and read-only one-offs |
| [smoke-bind-volumes.sh](../scripts/smoke-bind-volumes.sh) | Directory-backed volumes, independent writers, file size and content after a metadata refresh, read-only inheritance, and external reuse |
| [smoke-image-mounts.sh](../scripts/smoke-image-mounts.sh) | Image subpaths, links, deleted layer entries, retagging, and private staging cleanup |
| [smoke-init.sh](../scripts/smoke-init.sh) | Inherited networks and environment files, raw and interpolated values, network isolation, failure diagnostics, retry, per-replica steps, shared data, restart, and forced recreation |
| [smoke-jobs.sh](../scripts/smoke-jobs.sh) | Scheduled-only execution, repeated registration, resolved job environment, service discovery, secret mounts, live health recovery, host port publication and release, successful cleanup, and failed exit status |
| [smoke-job-volumes.sh](../scripts/smoke-job-volumes.sh) | First creation with `volumes_from`, conflicting targets, and read-only access to a replaced source |
| [smoke-operations.sh](../scripts/smoke-operations.sh) | Dependency labels with profiles and `--no-deps`, Docker CLI format preferences, statistics templates, event replay, replica file copies, one-off cleanup, alias collisions and attached exit status |
| [smoke-copy.sh](../scripts/smoke-copy.sh) | Tar streams, links, replica selection, stopped downloads, root ownership on binds, and numeric ownership on offline disks |
| [smoke-copy-read-only.sh](../scripts/smoke-copy-read-only.sh) | Writable binds, volumes, and tmpfs mounts under a read-only guest root |
| [smoke-commit.sh](../scripts/smoke-commit.sh) | Default and generated tags, saved service settings after a Compose file edit, Dockerfile changes in the OCI configuration, pause preservation, and recovery after a failed resume |
| [smoke-restart.sh](../scripts/smoke-restart.sh) | Retry limits, final exit status, automatic recovery, aliases, live health events, dependent restarts and cancellation during a retry delay |
| [smoke-foreground.sh](../scripts/smoke-foreground.sh) | Attached logs, interrupt handling, and shutdown of the foreground project |
| [smoke-health-diagnostics.sh](../scripts/smoke-health-diagnostics.sh) | Startup output during `up --wait`, failed probes, credential redaction, timeouts, recovery, and event replay |
| [smoke-health-diagnostics.sh --one-off](../scripts/smoke-health-diagnostics.sh) | Detached one-off health, disabled probes, retained exit status, no automatic restart, and removal with `--rm` |
| [smoke-exit.sh](../scripts/smoke-exit.sh) | Foreground exit policies, timestamps, attachment filters, and reuse of an existing worker |
| [smoke-wait-live.py](../scripts/smoke-wait-live.py) | Live exits from `wait`, `attach`, and foreground exit policies, observed exit recovery, `start --wait` completion dependencies, SIGINT and SIGTERM during attach without signal proxying, and unknown unobserved exits |
| [smoke-attach.sh](../scripts/smoke-attach.sh) | Live output without replay, signal forwarding, cancellation, and a terminal with closed stdin |
| [smoke-attach-resize.py](../scripts/smoke-attach-resize.py) | Terminal sizes on a selected replica and a detached run, an unaffected peer, and a guest redraw on reattachment at the same size |
| [smoke-observation.sh](../scripts/smoke-observation.sh) | Pipe control bytes, split terminal detach keys, reattachment, restored terminal settings, exit status, and history |
| [smoke-logging.sh](../scripts/smoke-logging.sh) | Rotation, compression, disabled logging, following restarts, and new replica discovery |
| [smoke-pause.sh](../scripts/smoke-pause.sh) | Main process, workers and health probes on two replicas, one-off isolation, resume and paused teardown |
| [smoke-network.sh](../scripts/smoke-network.sh) | Network membership, cross-project aliases through start, stop, replacement, removal, and attached one-off exit, links, guest hostnames, and domain names |
| [smoke-network-options.sh](../scripts/smoke-network-options.sh) | Hostname, assigned and automatic interface names, per-interface MTUs, MAC address, gateway, resolver settings, and readback of all 76 [kernel settings](sysctls.md) |
| [smoke-ports.py](../scripts/smoke-ports.py) | Automatic and ranged ports, completion dependencies, conflicts, and recreation |
| [smoke-provider-recovery.sh](../scripts/smoke-provider-recovery.sh) | JSON progress, recovery from an incomplete provider message, and teardown without a guest image |
| [smoke-provider.sh](../scripts/smoke-provider.sh) | Provider environment, guest relay, and teardown by project name |
| [smoke-loopback.py](../scripts/smoke-loopback.py) | Private IPv4 and IPv6 relay routes, endpoint changes, jobs, preservation of a file blocking a socket, retries, and cleanup |
| [smoke-models.sh](../scripts/smoke-models.sh) | Model helper arguments and endpoint variables |

The scheduled job tests wait for minute boundaries and need the Swift toolchain.
The launch proxy test needs `jq`, GNU `timeout`, and a cached `alpine:3.22` image.
To run it separately with a built executable, use `scripts/smoke-launch-proxy.sh "$binary"`. Omit the path to use the installed plugin.
The live wait test uses the installed plugin and a cached `alpine:3.22` image.
The main smoke test requires guest-to-guest HTTP and at least one working host route.
Run `scripts/smoke.sh --direct` to require the guest IP or `scripts/smoke.sh --forwarding` to require loopback forwarding.

### Build and registry checks

`make smoke-build` runs the first eight scripts.
The remaining scripts each have a separate make target.

| Script | Evidence |
| --- | --- |
| [smoke-build.sh](../scripts/smoke-build.sh) | Bake output, quiet build, watch rebuild, dry-run image cleanup, and repeated teardown |
| [smoke-build-cache.sh](../scripts/smoke-build-cache.sh) | Two registry cache exports, their layer contents, and inline cache records for arm64 and amd64 |
| [smoke-image-health.sh](../scripts/smoke-image-health.sh) | Image health checks, readiness, rotation, and events |
| [smoke-image-volumes.sh](../scripts/smoke-image-volumes.sh) | Image-declared volumes, renewal, overrides, jobs, and initialization |
| [smoke-copy-minimal.sh](../scripts/smoke-copy-minimal.sh) | Process listing without the probe itself, binary transfers, file modes, and ownership with BusyBox outside the guest search path |
| [smoke-build-sources.sh](../scripts/smoke-build-sources.sh) | HTTP, Git, and stdin builds, with optional Docker and isolated Buildx comparisons |
| [smoke-launch.sh](../scripts/smoke-launch.sh) | Entrypoint arguments, group membership, secret modes, and inherited mounts |
| [smoke-bridge.sh](../scripts/smoke-bridge.sh) | Local transformation image, template extraction, repeated transforms and output preservation after a failed conversion |
| [smoke-buildx.sh](../scripts/smoke-buildx.sh) | Named builder, lint failures, multi-platform import, attestations, startup platform selection, linked context updates, and cached rebuilds |
| [smoke-oci.sh](../scripts/smoke-oci.sh) | Bidirectional OCI 1.0 and 1.1 exchange with Docker Compose, digest loading, interpolation, environment isolation, remote startup and byte-for-byte image checks |
| [smoke-digests.sh](../scripts/smoke-digests.sh) | Compare a registry digest with Docker Buildx and confirm that resolving and locking images leave the Apple image store unchanged |

The OCI test also needs Docker Compose and `registry:3`.
It starts a temporary HTTP registry on a dedicated guest network and publishes a random loopback port.
If the host cannot reach that port, the test tries the guest IP.
It uses an isolated cache and points Docker at an unused socket.
The script tags a local Alpine image for the test registry and publishes it from a service with a build definition.
It checks the selected platform, the digest override and the application index.
It compares the uploaded index, manifest, config and layer byte for byte with the Apple image export, then removes the test tag.
The script builds an arm64 and amd64 image from scratch and checks the architecture label on each variant.
It verifies that both tags refer to the same index and both architectures survive publication with a default platform set.
It then removes a required amd64 input and checks that the failed build leaves both original tags intact.
It verifies that duplicate and unsafe filenames fail, including paths in overrides and initialization steps.
The test checks each client's default cache directory separately and compares models with a shared explicit project directory.
Docker Compose v5.8.1 truncates an inline `extends` mapping when it publishes the parent filename.
The test gives Docker an equivalent block mapping and tests the inline form through the Swift publisher.

The digest test needs Docker Buildx, HTTPS access to Docker Hub and one uncached Alpine tag from 3.18 through 3.21.
It checks service, job, initialization and volume image references without starting a guest.

## Diagnose the Apple runtime

Cache `alpine:3.22`, `busybox:1.37.0`, and `registry:3` in the Apple image store.
Run `make diagnose-apple` to exercise [the Apple CLI alone](../scripts/diagnose-apple.sh).
The script checks IPv4 loopback before and after a direct request, lists guest IPv6 addresses, and probes an IPv6 publication.
It tests a label containing an equals sign and compares the arm64 manifest digest before and after an HTTP registry round trip.
It also grows a file on the host and compares the first guest read with the read after a guest `stat`.
The script removes its temporary file, tag, containers, and network.

Check the output of each probe.
The script requires at least one working IPv4 route, a matching registry digest, and complete file contents after `stat`.
It reports IPv6 and label failures and a stale first read separately so the remaining probes can run.
For host-specific failures, follow the [port diagnostics](troubleshooting.md#the-port-exists-but-http-fails).
