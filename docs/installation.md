# Install and update the plugin

Use Apple Container 1.8 on Apple silicon with macOS 26 or later.
The standalone Swift executable has a macOS 15 deployment target.

## Build and install

1. Install [Apple Container](https://github.com/apple/container/tree/762220b3d13518565d5388996175ecc41b05d2f7#initial-install).
2. Install Xcode or Command Line Tools with Swift 6.2.4 or later.
   The pinned [Swift Collections release](https://github.com/apple/swift-collections/blob/1.7.8/README.md#minimum-required-swift-toolchain-version) sets the minimum compiler version.
3. From the repository root, choose the installation command below.

For a writable plugin directory, run `make install`.
Make infers `PREFIX` from the `container` command on `PATH` and falls back to `/usr/local`.
Apple discovers the plugin under `libexec/container-plugins` in the API server's installation root.
If you set `container system start --install-root`, pass the same directory as `PREFIX` to Make.
You can also set `PLUGIN_DIR` to that root's `libexec/container-plugins` directory.

```sh
make install PREFIX=/usr/local
```

If the plugin directory requires administrator privileges, build as your own user first.
Install the finished products with `sudo`.
This example uses a release build and the `/usr/local` prefix from Apple's signed installer.
For another installation root, change the final directory argument.

```sh
make build
sudo scripts/install.sh install "$(swift build -c release --show-bin-path)" /usr/local/libexec/container-plugins
```

The first build downloads the packages in `Package.resolved`.
Start the service and check plugin discovery.

```sh
container system start
container --help
container compose version --short
```

Look for `compose` in the command list and `0.1.0` in the version output.
The installer checks the staged executable with a Compose file on standard input.
It sets read permission on installed files and search permission on installed directories for all users.
To replace an existing plugin, the installer requires a regular `.owner` file containing `container-plugin/compose`.
The installer keeps the current plugin if a required resource is missing or a staged resource is a symbolic link.
Run the same install command to upgrade.

## Use the Docker spelling in an interactive shell

After verifying plugin discovery, define the alias in your current interactive shell.

```sh
alias docker=container
docker compose version --short
printf '%s\n' 'services: {web: {image: alpine:3.22}}' | docker compose -p example -f - config --services
```

The commands print the plugin version and `web`.
The alias applies to commands that your shell expands after you define it.
Use `container compose` explicitly in scripts and tools that launch an executable by name.
The same alias sends other `docker` subcommands to Apple Container's native CLI.
See the [native CLI compatibility milestone](https://github.com/container-plugin/coordination/milestone/1) for differences in commands such as `ps`, `network`, and `buildx`.

## Check a Compose file offline

You can run the executable directly without starting Apple Container.
Use a project name when the input comes from standard input.

```sh
swift build --product compose
printf '%s\n' 'services: {web: {image: alpine:3.22}}' | "$(swift build --show-bin-path)/compose" -p example -f - config --format json
```

The JSON contains the `web` service and the `example_default` network.
For offline checks, use local Compose files and leave image tags unresolved.
Digest resolution and lock generation contact the registry for each unpinned image, including cached tags.
An image reference that already contains a digest needs no lookup.

The default runtime uses the Apple CLI and the Swift client for its API server.
Keep the installed Apple Container version compatible with the pinned client in `Package.resolved`.
Named [Buildx builders](compatibility.md#build-images), [external providers](compatibility.md#external-providers), and [model runners](compatibility.md#model-endpoints) have separate prerequisites.

## Package or stage a build

```sh
make test-package
make install DESTDIR="$PWD/.build/stage" PREFIX=/usr/local
```

The archive at `.build/container-compose.tar.gz` contains the whole `compose` directory.
Keep the resource bundles and the copied Swift runtime libraries beside `bin/compose`.
The bundles contain the Compose schema, JSON meta-schemas, and dependency privacy manifests.
Keep `NOTICE` and `Licenses` at the root of the `compose` directory.
The archive is a local build for the host architecture.
The build process does not sign it with a Developer ID or notarize it.
Maintainers preparing a signed cask can follow the [Homebrew release runbook](homebrew-release.md).

## Uninstall

Before uninstalling, stop managed services with `container compose stop`.
Use `container compose down` to remove a project, unregister schedules, and tear down providers and their relays.
Keep the original Compose files and provider executables available until teardown finishes.
Use the same `PREFIX`, `PLUGIN_DIR`, and `DESTDIR` settings you supplied during installation.
For a writable plugin directory, run the following command.

```sh
make uninstall
```

If you installed with administrator privileges, remove the plugin with the same privileges and directory.

```sh
sudo scripts/install.sh uninstall '' /usr/local/libexec/container-plugins
```

Uninstalling removes the plugin files.
Containers, images, project data, and runtime files remain on the host until you remove the corresponding resources.
