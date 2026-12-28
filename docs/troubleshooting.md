# Troubleshoot a project

## Apple Container cannot find the plugin

Run `container system version`.
Check that it lists both the CLI and the API server.
If the server is unavailable, run `container system start`.

Check the CLI path and the installation directory.

```sh
command -v container
container --help
container compose version
```

Apple's [plugin loader](https://github.com/apple/container/blob/1.8.0/Sources/ContainerPlugin/PluginLoader.swift) looks under `libexec/container-plugins` in the installation root.
The comment in [PluginConfig.swift](https://github.com/apple/container/blob/1.8.0/Sources/ContainerPlugin/PluginConfig.swift) names an older `user-plugins` path.
Use the loader's path with [the install command](installation.md#build-and-install).

If the installer reports an unmanaged directory, inspect the existing plugin before you replace it.
The installer refuses to overwrite directories it does not own.

## A file validates but startup fails

Run the following commands with the same file, project name, profiles, and environment.

```sh
container compose config --quiet
container compose config --services
container compose --dry-run up -d
```

Fix the first reported field or resource conflict.
For a rejected feature, check the [runtime limits](compatibility.md#service-lifecycle).
If an environment variable has an unexpected value, compare `config --variables` with your shell and selected dotenv files.
Keep `config --environment` out of public logs.

The plugin can apply some settings that the standalone Apple 1.8.0 CLI rejects.
For example, a label value can contain `=` because Compose passes the value through the Swift client.
Check `container inspect NAME` to see the resulting label and supplemental group IDs.
For a missing `group_add` name, check the service image's `/etc/group` or use a numeric ID.

## The Compose file is missing or invalid

Use the existing project name to inspect its containers.
If the default dotenv file fails to load, pass `--env-file /dev/null`.

```sh
container compose --env-file /dev/null -p PROJECT ps -a
```

To start a stopped replica, run `container compose --env-file /dev/null -p PROJECT start SERVICE`.
The existing container keeps the environment and labels saved at creation.
See [project-name lookup](compatibility.md#use-existing-containers-by-project-name) for other commands.

## A digest or image differs from the local tag

`config --resolve-image-digests` and `config --lock-image-digests` resolve tags at the registry.
A local build with the same tag can have different contents.
Use an image reference with a digest to pin a specific published version.

If `create` reports a missing image, check the requested platform, `pull_policy`, and the selected services.
Include any service that builds the image in the same invocation.
Check `pre_start` images and `type: image` mount sources as well as the main image.

## The port exists but HTTP fails

For the quickstart, check the application inside the project network first.

```sh
container compose run --rm -T client
container compose port web 8080
container compose logs web
```

If the client prints the greeting, compare a host request to the guest with a request through the published endpoint.
These commands require `jq` and `curl`.

```sh
id=$(container compose ps -q web)
ip=$(container inspect "$id" | jq -er '.[0].status.networks[0].ipv4Address | split("/")[0]')
endpoint=$(container compose port web 8080)
curl --noproxy '*' --max-time 10 "http://$ip:8080/"
curl --noproxy '*' --max-time 10 "http://$endpoint/"
```

A mapping confirms where Apple registered the port.
If the guest answers directly and the published endpoint fails, check `container system logs` and the host's network settings.
Use the guest client or the reachable guest address while you investigate.
If a different port appears after recreation, check for a fixed port, a host range, or an automatic assignment such as `WEB_PORT=0`.

To compare the same routes without the Compose plugin, run `make diagnose-apple` from the repository root.
The [standalone checks](verification.md#diagnose-the-apple-runtime) also probe IPv6, registry transfers, and label parsing.
On the verification Mac, IPv4 loopback reset on an earlier run and worked on a later run.
The [later standalone run](https://github.com/container-plugin/compose/issues/15#issuecomment-8087585049) still saw an IPv6 loopback reset.
Apple accepted the mapping, but the Linux guest had only loopback and link-local IPv6 addresses.

## An image transfer fails during registry testing

`pull` uses Apple's image service.
For [`push` and `build --push`](compatibility.md#push-images), the Swift OCI client sends manifests and layers from Apple's local image store.
All three commands use HTTPS.
Like [Docker Compose](https://github.com/docker/compose/blob/051fa5e1c71ba3e3e97d99b890c2620ef40b4f0c/cmd/compose/compose.go#L265), the plugin limits the global `--insecure-registry` option to Compose artifacts.
It does not switch ordinary service image transfers to HTTP.

For an isolated development registry, check its `/v2/` endpoint from the host.
Compare the transfer with `container image push --scheme http` and `container image pull --scheme http` using a disposable tag.
An earlier Apple CLI run returned `Network is down` for a guest registry.
A later loopback push and pull succeeded and preserved the arm64 manifest digest.
Keep credentials off HTTP connections.

The [project publisher](compatibility.md#share-a-project-through-an-oci-registry) uses the same Swift OCI client.
If an image push reports missing local content, check the selected tag and platform with `container image inspect`.
For `publish --app`, check that the source registry permits reads and the destination permits writes.
The project tag can already exist if a later application image transfer fails.

## A provider failed during startup

Run `container compose down` with the same project name, files, and provider executable.
The registration can survive a failed startup so the provider can release resources it already created.
If the original definition is missing, restore it before retrying cleanup.
For a removed local provider with no options or other service settings, use `down --remove-orphans` with the same project files.

## Logs are missing after a restart

Run `container compose ps -a` to check the replica and `container compose logs SERVICE` to read available history.
Check the [log driver and retention settings](compatibility.md#read-service-logs), especially `none` and `mode: non-blocking`.
For output from a start outside Compose, use plain `logs` to read the available native output.
Run `container compose restart SERVICE` to start a new observed session when an interruption is acceptable.

## Wait reports a stop without an exit code

For a guest you start with `container start`, run `container compose wait SERVICE` while the guest is still running.
Use `container compose attach --no-stdin SERVICE` to read live output and receive the exit code when available.
For a guest that has already stopped, `container compose ps -a --format json` shows `null` when Compose has no saved code for that start.

## A guest reads only part of an updated file

When a host file grows, Apple Container 1.8.0 can return the previous number of bytes on the first guest read.
In a standalone test, the host replaced `one` and a newline with `second-value` and a newline.
The guest read `seco`, then reported 13 bytes with `stat` and read the full value.

For an image with `stat`, check the size inside the guest and reopen the file.
Replace `web` and `/data/message` with the service and path in your project.

```sh
container compose exec -T web stat -c %s /data/message
container compose exec -T web cat /data/message
```

Compare the result with the host file.
Run [the standalone Apple checks](verification.md#diagnose-the-apple-runtime) to test the same behavior without Compose.
For applications that must see a complete update, verify the expected length or content before using the file.

## A volume has another writer

Use `container list --all` and `container inspect NAME` to find other attachments.
Stop the other writer before you start a service that needs the disk.
For simultaneous readers, declare `:ro` on each mount.
For simultaneous writers, mount the same host directory into each guest.

## A dependency or init step failed

Read the first failing command and exit status.
For a dependency failure, check `container compose ps -a` and `container compose logs SERVICE`.
For a failed `pre_start` step, use the output from the command that ran it.
The error identifies the step, runner, image, and exit status.
Use text progress to see the end of the hook's diagnostics.
Compose requests automatic removal of the helper on exit, including when the step fails.
If Compose warns that it cannot confirm removal, check `container list --all` and `container inspect NAME` for the reported runner.
An interrupted Apple request can finish after the local command exits.
Leave staged files and volumes in place while a runner might still mount them.
After you confirm that the project can stop, `container compose down` also removes retained init runners.
Run `container compose up -d` after correcting the cause.
The plugin retries failed init steps and preserves successful steps for the same container.
To repeat initialization after a successful run, use `container compose up -d --force-recreate SERVICE`.

If a container disappeared outside Compose, inspect its project state before you remove any host files.
The plugin keeps generated content under `~/Library/Application Support/container-compose`.
A running guest can still depend on those files.
