# Prepare and verify a Homebrew release

Use this runbook for [release preparation #17](https://github.com/container-plugin/compose/issues/17) and [installed verification #18](https://github.com/container-plugin/compose/issues/18).
Apply OCI Image, Distribution, and Runtime requirements first. Check Docker CLI familiarity and Compose interoperability separately. Record upstream limits with the exact Apple Container version and a reproduction. See the [OCI Image](https://specs.opencontainers.org/image-spec/), [Distribution](https://specs.opencontainers.org/distribution-spec/), and [Runtime](https://specs.opencontainers.org/runtime-spec/) specifications and the [repository verification guide](verification.md).

## Build and notarize the ZIP

Use an arm64 Mac with macOS 26 or later and the [source build toolchain](installation.md#build-and-install). Build a clean release commit after [#64](https://github.com/container-plugin/compose/issues/64) records the approved project license. Record the commit, Swift version, and results from the [repository verification guide](verification.md), including Swift and packaging tests, the pinned Compose comparison, and the installed Apple guest checks. Run this block from the repository root in a shell that stops on unexpected failures.

```sh
test -s LICENSE
git rev-parse HEAD
swift --version
make test-package
stage=$(mktemp -d)
tar -xzf .build/container-compose.tar.gz -C "$stage"
install -m 644 LICENSE "$stage/compose/LICENSE"
file "$stage/compose/bin/compose"
version=$("$stage/compose/bin/compose" version --short)
archive="$stage/container-compose-$version-arm64.zip"
```

Keep the top-level `compose/` directory and its full contents, including `.owner`, `config.toml`, `bin/compose`, the Swift libraries and resource bundles in `bin/`, `LICENSE`, `NOTICE`, and `Licenses/`. Confirm the executable is arm64 and reports the release version before signing.

Set `signing_identity` to the approved Developer ID Application identity and `notary_profile` to its authorized `notarytool` Keychain profile. Inventory the Mach-O files with `file`. Verify signatures on Apple-signed Swift libraries and sign any remaining project Mach-O code before signing `bin/compose`. Use the Hardened Runtime and a secure timestamp. See [Apple's signing requirements](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).

```sh
codesign --force --sign "$signing_identity" --options runtime --timestamp "$stage/compose/bin/compose"
codesign --verify --strict --verbose=2 "$stage/compose/bin/compose"
codesign --display --verbose=4 "$stage/compose/bin/compose"
ditto -c -k --keepParent "$stage/compose" "$archive"
xcrun notarytool submit "$archive" --keychain-profile "$notary_profile" --wait
shasum -a 256 "$archive"
```

Confirm the expected signing authority, Team ID, runtime flag, and timestamp. Require `Accepted` from `notarytool` and retain the submission ID. Retrieve the submission log with `xcrun notarytool log` if Apple reports a failure. ZIP archives and standalone binaries use the online ticket for this layout. See [Apple's ZIP and stapling guidance](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow#Staple-the-ticket-to-your-distribution).

Stage the accepted ZIP at the authorized immutable, versioned HTTPS release asset URL. On the consumer host, set `asset_url` and `asset_sha256` to that URL and the accepted ZIP's hash. Verify the downloaded bytes before extraction.

```sh
download=$(mktemp -d)
curl --fail --location --proto '=https' --proto-redir '=https' "$asset_url" -o "$download/compose.zip"
printf '%s  %s\n' "$asset_sha256" "$download/compose.zip" | shasum -a 256 -c -
ditto -x -k "$download/compose.zip" "$download/extracted"
codesign --verify --strict --verbose=2 "$download/extracted/compose/bin/compose"
```

Verify the library signatures and check the extracted license, notices, configuration, and resources. Record the URL, commit, CLI version, SHA-256, and notarization result together. Keep the release bytes fixed once the URL and hash are recorded.

From the release checkout, run the HTTPS registry fixtures against the extracted executable. They verify OCI project publication and loading, referrers fallback, and preservation of the full image index on push. Use the installed guest check below for the runtime boundary.

```sh
binary="$download/extracted/compose/bin/compose"
test "$("$binary" version --short)" = "$version"
python3 -B scripts/smoke-oci-transport.py --https-only "$binary"
python3 -B scripts/smoke-image-push.py --compose "$binary"
```

## Prepare the cask

Use the first-party `container-compose` cask selected in [#16](https://github.com/container-plugin/compose/issues/16). Set `version`, `url`, and `sha256` from the verified ZIP. Reuse the activation metadata proven by the prototype. See the [Homebrew Cask Cookbook](https://docs.brew.sh/Cask-Cookbook#stanza-flight_steps).

```ruby
depends_on arch: :arm64
depends_on formula: "container"
depends_on macos: :tahoe

postflight_steps do
  symlink "compose", "libexec/container-plugins/compose",
          source_base: :staged_path, target_base: :homebrew_prefix, remove_on_uninstall: true
end
```

Homebrew owns the versioned bundle in its Caskroom and the discovery symlink under `$(brew --prefix)/libexec/container-plugins/compose`. Keep occupied manual paths and live or dangling foreign symlinks intact. Homebrew installs the `container` formula first. Use Apple Container 1.8.0 as the verified baseline and record the actual client and server versions, since the formula dependency resolves independently of the cask. The base plugin needs Apple Container. A selected Buildx backend has its own optional prerequisites. See the [Homebrew Container formula](https://formulae.brew.sh/formula/container) and [Buildx compatibility notes](compatibility.md#build-images).

Use a local staging tap for prepublication checks. Register it with `brew tap <owner/tap> <local-git-url>` and set `cask` to the tap-qualified `container-compose` token. Run `brew audit --strict --online --cask "$cask"` and `brew fetch --cask "$cask"` against each candidate. Use Homebrew's developer tooling if audit requires its developer gems. See the [Homebrew manpage](https://docs.brew.sh/Manpage#audit-options-formulacask-).

## Verify the installed consumer

Use a disposable arm64 macOS environment with a logged-in user, working Apple virtualization, standard Homebrew quarantine, and network access for Gatekeeper, the kernel, and the image registry. Start with Homebrew installed and with Apple Container, Compose, and Docker absent. Use two signed and notarized ZIPs that report distinct CLI versions. Record `sw_vers`, `uname -m`, `brew --version`, and both cask versions and hashes.

```sh
brew install --cask "$cask"
brew list --versions --formula container
prefix=$(brew --prefix)
link="$prefix/libexec/container-plugins/compose"
test -L "$link"
readlink "$link"
xattr -p com.apple.quarantine "$link/bin/compose"
command -v container
brew services start container
```

Confirm the link targets the installed version in the Caskroom and the client resolves to the Homebrew prefix. Wait for `container system version --format json` to report both client and server. In `launchctl print "gui/$(id -u)/com.apple.container.apiserver"`, verify that the executable is in Homebrew's Container keg and `CONTAINER_INSTALL_ROOT` matches the Homebrew prefix for a prefix launch or the formula's keg root for a service launch. For a keg root, check that its `libexec/container-plugins` resolves to the prefix directory. Run `container system kernel set --recommended` before running a guest. See the [formula's service and plugin configuration](https://github.com/Homebrew/homebrew-core/blob/HEAD/Formula/c/container.rb).

Confirm `container compose version --short` reports the release version. With `image_ref` set to a full BusyBox OCI reference pinned to a digest that supports `linux/arm64`, run this smoke test in the disposable environment. Capture the observed response and check that teardown removes the test project.

```sh
(
  set -eu
  : "${image_ref:?Set image_ref to an arm64-capable BusyBox digest reference}"
  work=$(mktemp -d)
  project="brew-compose-$(uuidgen | tr '[:upper:]' '[:lower:]')"
  export COMPOSE_DISABLE_ENV_FILE=1
  unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
  cd "$work"
  cat > compose.yaml <<EOF
services:
  web:
    image: ${image_ref}
    command: [sh, -ec, 'mkdir -p /www && echo brew-compose-ok > /www/index.html && exec httpd -f -p 8080 -h /www']
    healthcheck:
      test: [CMD, wget, -qO, /dev/null, 'http://127.0.0.1:8080/']
      interval: 1s
      timeout: 3s
      retries: 10
EOF
  cleanup() {
    trap - EXIT
    result=$1
    if container compose -p "$project" down --volumes; then
      rm -r "$work" || result=1
    else
      result=1
    fi
    exit "$result"
  }
  trap 'cleanup "$?"' EXIT
  trap 'exit 1' HUP INT TERM
  test "$(container compose -p "$project" config --services)" = web
  printf '%s\n' 'services: {web: {image: []}}' > invalid.yaml
  if container compose -p "$project" -f invalid.yaml config --quiet; then
    exit 1
  fi
  container compose -p "$project" up --wait --wait-timeout 60
  response=$(container compose -p "$project" exec -T web wget -qO- http://127.0.0.1:8080/)
  printf '%s\n' "$response"
  test "$response" = brew-compose-ok
  cleanup 0
)
```

Advance the staging tap to the second archive and run `brew upgrade --cask "$cask"`. Check the link target, `container compose version --short`, and valid model loading again. Run `brew uninstall --cask "$cask"` after teardown. Verify that the owned link is gone and `container compose version --short` fails through discovery. Check Apple Container, a sibling plugin, and a marker in an unrelated project's data before and after uninstall.

On the disposable host, test an occupied manual directory, a live foreign symlink, and a dangling foreign symlink at the discovery path. Verify that install refuses each occupied path and uninstall preserves each foreign replacement. Record the exit status and the path or data preserved in each case. See [Homebrew upgrade and uninstall semantics](https://docs.brew.sh/Manpage#upgrade-options-installed_formulainstalled_cask-).

## Publish to the authorized tap

Keep tap publication behind [#63](https://github.com/container-plugin/compose/issues/63). Use the confirmed first-party tap destination after #64 supplies the included license, #17 verifies the release URL and hash, and #18 verifies the installed consumer. After publication, use the real tap in a disposable environment and repeat resolution and installation with `brew install --cask "$cask"`. Document `brew install --cask`, `brew upgrade --cask`, and `brew uninstall --cask` with the real tap-qualified token. For Apple's signed package or a custom service root, use the [source installer and the active installation root](installation.md#build-and-install).

The #16 prototype exercised Homebrew activation and ownership with a preseeded dependency and a synthetic upgrade. Gatekeeper rejected its ad hoc-signed executable under standard quarantine. Record the signed release, fresh dependency install, real guest response, and distinct-version upgrade as #17 and #18 evidence when each check runs.
