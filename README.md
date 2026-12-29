# Apple Container Compose

Run a Compose project on Apple silicon with `container compose`.
The Swift plugin reads Compose files and manages Linux containers, networks, volumes, and images through the [Apple Container](https://github.com/apple/container) CLI and Swift client.
The default build and runtime paths work without Docker.
You can [select a Buildx builder](docs/compatibility.md#build-images), [configure model endpoints](docs/compatibility.md#model-endpoints), or [publish a Compose project to an OCI registry](docs/compatibility.md#share-a-project-through-an-oci-registry).

## Install from source

Use a Mac with Apple silicon, macOS 26 or later, and Apple Container 1.8.
Install Xcode or Command Line Tools with Swift 6.2.4 or later.
For Apple's signed package, the plugin directory is `/usr/local/libexec/container-plugins`.
If that directory requires administrator privileges, follow the [installation guide](docs/installation.md#build-and-install).
For a writable plugin directory, run these commands at the root of this checkout.

```sh
swift --version
make install
container system start
container compose version
```

Expect `Apple Container Compose version 0.1.0`.
For a custom prefix, offline configuration checks, a shell alias, or removal, see [Install and update the plugin](docs/installation.md).

## Run a web server and a client

Start the [quickstart project](examples/quickstart/compose.yaml).
The server writes a greeting to a named volume and serves it over HTTP.

```sh
cd examples/quickstart
container compose config --services
container compose up --wait --wait-timeout 45
container compose ps
container compose run --rm -T client
```

The default profile lists `web`.
Selecting `client` activates its `tools` profile.
The client waits for the server's health check, looks up `origin` on the project network, and prints `Hello from Apple Container Compose`.

Change the greeting and run the client again.

```sh
export GREETING="Hello again"
container compose up --wait --wait-timeout 45
container compose run --rm -T client
container compose logs --tail 5 web
container compose port web 8080
```

The server now returns `Hello again`.
The default host endpoint is `127.0.0.1:8080`.
Set `WEB_PORT=0` before `up` to allocate a free port.
If a host request fails, [check forwarding separately](docs/troubleshooting.md#the-port-exists-but-http-fails).

Remove the containers and the project network with `container compose down`.
To delete the example's saved data too, run the following command.

```sh
container compose down --volumes
```

## Compatibility and verification

`config` checks the Compose model.
Use `container compose --dry-run up -d` to preview the planned operations and check launch settings.
Run the project on Apple Container to check guest behavior and readiness.
Use `container compose --all-resources up --no-start` to prepare declared networks and volumes for a project whose services are in inactive profiles.
The [reference comparison results](docs/verification.md#reference-results) cover model loading.
Apple runs each service replica in its own Linux VM.
Use a [directory bind](docs/compatibility.md#networks-and-storage) for concurrent writers.
Compose can read [guest proxy defaults](docs/compatibility.md#set-guest-proxy-defaults) from Docker's client configuration.
After a Mac restart, run `up` again to resume [supervision](docs/compatibility.md#restart-policies-and-health-checks) and [schedules](docs/compatibility.md#jobs).

- [Compatibility reference](docs/compatibility.md) lists commands, runtime behavior, and known differences.
- [Troubleshooting](docs/troubleshooting.md) covers discovery, networking, storage, and failed initialization.
- [Verification](docs/verification.md) explains the Swift tests, Docker comparisons, packaging checks, and native smoke tests.
- [Contributing](CONTRIBUTING.md) describes the source layout and how to test a change.
- The [OCI conformance and Compose interoperability milestone](https://github.com/container-plugin/compose/milestone/2) tracks remaining compatibility work.
- The [Homebrew distribution milestone](https://github.com/container-plugin/compose/milestone/3) tracks packaging and installed consumer verification.
- [Third-party notices](NOTICE) identify the dependencies and the bundled Compose schema.
