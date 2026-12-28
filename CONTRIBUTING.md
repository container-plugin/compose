# Contribute a change

Start with a minimal Compose file and a command that shows the difference.
For configuration changes, compare parsed YAML and JSON and record both exit statuses.
For runtime changes, exercise the installed plugin on a disposable project.

## Choose where to make the change

| Area | Source |
| --- | --- |
| SwiftPM executable and plugin metadata | `Sources/compose/main.swift` and `plugin/config.toml` |
| Docker Compose comparisons | `Sources/ComposeCompare/main.swift` and `scripts/compare.sh` |
| Child process groups and cleanup | `Sources/CommandProcess/ProcessGroup.swift` and `SupervisedCommand.swift` |
| Command definitions, help, argument parsing, and dispatch | `CommandLine.swift`, `CommandHelp.swift`, `Options.swift`, and `Compose.swift` |
| Discovery, project-name fallback, merging, and validation | `ProjectLoader.swift`, `ProjectDocuments.swift`, `ComposeYAML.swift`, and `ComposeMerge.swift` |
| Interpolation and normalization | `DotEnv.swift`, `Interpolation.swift`, `ServiceEnvironment.swift`, and `Normalizer*.swift` |
| Project selection and configuration output | `Project.swift`, `ProjectResolution.swift`, `Configuration.swift`, `ConfigHash.swift`, `ConfigVariables.swift`, and `VariableModel.swift` |
| Apple CLI, Swift client, launch settings, and port allocation | `AppleCLI.swift`, `Native*.swift`, `Create*.swift`, `ExecEnvironment.swift`, `LaunchResources.swift`, and `PortPlan.swift` |
| Reconciliation, pause, storage, and networking | `Lifecycle.swift`, `Pause.swift`, `ProjectResources.swift`, `RuntimeFiles.swift`, and `ServiceHosts.swift` |
| Startup, dependency checks, and foreground execution | `Readiness.swift`, `DependencyWaits.swift`, `InitSteps.swift`, `ServiceHooks.swift`, `Foreground.swift`, `ExitStatus.swift`, and `Session.swift` |
| Health checks and restart policies | `Health.swift`, `ServiceSettings.swift`, `ServiceSupervisor.swift`, and `RestartPolicy.swift` |
| Managed input, logs, and events | `ServiceInput.swift`, `ServiceOutput.swift`, `Log*.swift`, `ManagedLogs.swift`, `OperationsLogs.swift`, and `Events.swift` |
| Providers and model endpoints | `Provider*.swift`, `Model*.swift`, and `DockerPlugins.swift` |
| Command progress, terminal controls, and concurrency | `Progress.swift`, `TerminalProgress.swift`, `InteractiveMenu.swift`, and `ParallelWork.swift` |
| Scheduled jobs | `JobSchedule.swift`, `ScheduledJob.swift` and `JobSupervisor.swift` |
| Builds, image transfers, and cleanup | `BakePlan.swift`, `BuildCache.swift`, `BuildSource.swift`, `BuildxBuild.swift`, `ImageBuild.swift`, `MultiPlatformBuild.swift`, `ImageCommands.swift`, and `ImageRemoval.swift` |
| OCI distribution and remote sources | `Publisher.swift`, `PublishSources.swift`, `ArtifactFiles.swift`, `OCI*.swift`, and `Git*.swift` |
| Bridge transformations and staged output | `Bridge.swift` and `BridgeOutput.swift` |
| Service commands and output formatting | `Operations*.swift`, `Commit*.swift`, and `OutputTemplate*.swift` |
| File transfers, mounts, and volume initialization | `*Copy*.swift`, `Bind*.swift`, `ImageMount*.swift`, `SharedVolumes.swift`, and `Volume*.swift` |
| Watch mode | `Watch*.swift` |

Swift source paths without a directory refer to `Sources/ComposeKit`.
Keep the plugin and loader in Swift.
Pass commands and file paths as separate arguments when launching `container`, Docker Buildx, or a Compose worker.
Use the Apple Swift client when the CLI cannot represent a setting.
For launch changes, check both the configuration in `container inspect` and the value inside a running guest.

## Verify the change

1. Add a regression test in `Tests/ComposeKitTests` or a Compose file under `Tests/Fixtures`.
2. Run `make format` and review the result.
3. Run `make check`.
4. Run the relevant [comparison or native test](docs/verification.md).
5. Update the [compatibility reference](docs/compatibility.md) when a command or field changes.

Keep real credentials out of fixtures and reports.
Replace host paths, environment values, and image registry credentials with synthetic examples.
For changes to OCI distribution, run `make smoke-oci-transport` against the disposable HTTP registry.
Run `make smoke-oci` to check application image transfers and remote startup on Apple Container.
For a suspected runtime limitation, reproduce it with the Apple CLI and check the pinned Swift client and Linux runtime.
Record the results in [issue #4](https://github.com/container-plugin/compose/issues/4).
For dependency changes, check the generated SwiftPM bundles, privacy manifests and notices in the release archive.

## Update the Compose schema

The resource at `Sources/ComposeKit/Resources/compose-spec.json` is a copy of the [Compose Specification schema](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/schema/compose-spec.json).
When you replace the schema, record its revision here and review the changes to `NOTICE` and `Licenses/compose-spec.txt`.
Run both comparison suites and add cases for any changed validation rule.
