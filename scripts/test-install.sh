#!/bin/sh
set -eu

case $# in
    1|2) ;;
    *) echo "Usage: $0 PRODUCTS [ARCHIVE]" >&2; exit 2 ;;
esac
installer=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)/install.sh
repo=$(dirname -- "$(dirname -- "$installer")")
products=$(CDPATH='' cd -- "$1" && pwd -P)
archive=${2-}
test_root=$(mktemp -d "${TMPDIR:-/tmp}/compose-test.XXXXXXXX")
trap 'rm -rf "$test_root"' EXIT
plugins=$test_root/'staged plugins'
plugin=$plugins/compose
work=$test_root/'working directory'
mkdir -p "$plugins" "$work"
printf 'services: {check: {image: alpine}}\n' > "$work/compose.yaml"
printf 'services: {check: {image: alpine, unknown_property: true}}\n' > "$work/invalid.yaml"

fail() {
    echo "$*" >&2
    exit 1
}

expect_failure() {
    if "$@" > "$test_root/refusal.log" 2>&1; then
        fail "Expected failure from $*"
    fi
}

bundle_resources() {
    if [ -d "$1/Contents/Resources" ]; then
        printf '%s\n' "$1/Contents/Resources"
    else
        printf '%s\n' "$1"
    fi
}

validate_plugin() (
    candidate=$1
    test -x "$candidate/bin/compose"
    cmp "$products/compose" "$candidate/bin/compose"
    cmp "$repo/plugin/config.toml" "$candidate/config.toml"
    cmp "$repo/NOTICE" "$candidate/NOTICE"
    diff -r "$repo/Licenses" "$candidate/Licenses"
    for bundle in "$products"/*.bundle; do
        diff -r "$bundle" "$candidate/bin/${bundle##*/}"
    done
    for module in SwiftProtobuf_SwiftProtobuf swift-crypto_CCryptoBoringSSL \
        swift-crypto_CCryptoBoringSSLShims swift-crypto_Crypto swift-crypto_CryptoBoringWrapper \
        swift-crypto_CryptoExtras swift-nio-ssl_NIOSSL swift-nio_NIOPosix swift-nio__NIOFileSystem; do
        test -s "$(bundle_resources "$candidate/bin/$module.bundle")/PrivacyInfo.xcprivacy"
    done
    linked_libraries=$(xcrun otool -L "$candidate/bin/compose")
    swift_libraries=$(printf '%s\n' "$linked_libraries" | awk '$1 ~ /^@rpath\/libswift.*\.dylib$/ {print $1}')
    for library in $swift_libraries; do
        file=$candidate/bin/${library#@rpath/}
        if [ ! -f "$file" ] || [ -L "$file" ]; then
            fail "Missing Swift compatibility library $file"
        fi
    done
    cd "$work"
    services=$(env -i PATH=/usr/bin:/bin "$candidate/bin/compose" -p installcheck config --services)
    [ "$services" = check ] || fail "Expected the installed CLI to list check, got $services"
    expect_failure env -i PATH=/usr/bin:/bin "$candidate/bin/compose" -p installcheck -f invalid.yaml config -q
    if ! grep -qF 'unknown_property' "$test_root/refusal.log"; then
        cat "$test_root/refusal.log" >&2
        fail 'Expected the installed CLI to reject unknown_property'
    fi
)

mkdir "$plugin"
printf 'foreign\n' > "$plugin/keep"
expect_failure "$installer" install "$products" "$plugins"
expect_failure "$installer" uninstall '' "$plugins"
test "$(cat "$plugin/keep")" = foreign

printf 'container-plugin/compose\n' > "$work/foreign-owner"
ln -s "$work/foreign-owner" "$plugin/.owner"
expect_failure "$installer" install "$products" "$plugins"
expect_failure "$installer" uninstall '' "$plugins"
test "$(cat "$plugin/keep")" = foreign
rm "$plugin/.owner" "$plugin/keep"
rmdir "$plugin"

ln -s "$work" "$plugin"
expect_failure "$installer" install "$products" "$plugins"
expect_failure "$installer" uninstall '' "$plugins"
test -f "$work/compose.yaml"
test -L "$plugin"
rm "$plugin"

incomplete=$test_root/incomplete
mkdir "$incomplete"
cp -RP "$products/compose" "$products"/*.bundle "$incomplete/"
chmod -R go-rwx "$incomplete"
(cd "$work" && umask 077 && "$installer" install "$incomplete" "$plugins")
inaccessible=$(find "$plugin" \( -type d ! -perm -005 -o -type f ! -perm -004 \) -print -quit)
[ -z "$inaccessible" ] || fail "The plugin cannot be read or traversed by other users at $inaccessible"
validate_plugin "$plugin"

touch "$plugins/unrelated-plugin" "$plugin/old-file"
protobuf_bundle=$incomplete/SwiftProtobuf_SwiftProtobuf.bundle
protobuf_resources=$(bundle_resources "$protobuf_bundle")
protobuf_manifest=$protobuf_resources/PrivacyInfo.xcprivacy

mv "$protobuf_bundle" "$test_root/removed-bundle"
expect_failure "$installer" install "$incomplete" "$plugins"
grep -qF 'Missing build resource' "$test_root/refusal.log"
test -f "$plugin/old-file"
mv "$test_root/removed-bundle" "$protobuf_bundle"

mv "$protobuf_manifest" "$test_root/removed-manifest"
expect_failure "$installer" install "$incomplete" "$plugins"
grep -qF 'Missing build resource' "$test_root/refusal.log"
test -f "$plugin/old-file"
mv "$test_root/removed-manifest" "$protobuf_manifest"

meta_schema=$(bundle_resources "$incomplete/swift-json-schema_JSONSchema.bundle")/validation.json
mv "$meta_schema" "$test_root/removed-meta-schema"
expect_failure "$installer" install "$incomplete" "$plugins"
grep -qF "Missing build resource $meta_schema" "$test_root/refusal.log"
test -f "$plugin/old-file"
mv "$test_root/removed-meta-schema" "$meta_schema"

ln -s "$work/foreign-owner" "$protobuf_resources/symlink"
expect_failure "$installer" install "$incomplete" "$plugins"
grep -qF 'Refusing to package a symbolic link' "$test_root/refusal.log"
test -f "$plugin/old-file"
validate_plugin "$plugin"

"$installer" install "$products" "$plugins" &
first=$!
"$installer" install "$products" "$plugins" &
second=$!
wait "$first" || fail 'First reinstall failed'
wait "$second" || fail 'Second reinstall failed'
test ! -e "$plugin/old-file"
validate_plugin "$plugin"

"$installer" uninstall '' "$plugins"
"$installer" uninstall '' "$plugins"
test ! -e "$plugin"
test -f "$plugins/unrelated-plugin"

if [ -n "$archive" ]; then
    /usr/bin/tar --options 'tar:!mac-ext' -tzf "$archive" > "$test_root/entries"
    if grep -Eq '(^|/)\._' "$test_root/entries" || grep -Evq '^compose/' "$test_root/entries"; then
        fail 'The package must contain only the compose plugin without AppleDouble metadata'
    fi
    python3 -B - "$archive" <<'PYTHON'
import sys
import tarfile

with tarfile.open(sys.argv[1], "r:gz") as archive:
    for member in archive:
        if (member.uid, member.gid, member.uname, member.gname) != (0, 0, "root", "wheel"):
            raise SystemExit(
                f"{member.name}: expected archive owner root:wheel (0:0), "
                f"got {member.uname!r}:{member.gname!r} ({member.uid}:{member.gid})"
            )
PYTHON
    mkdir "$test_root/archive"
    tar -xzf "$archive" -C "$test_root/archive"
    validate_plugin "$test_root/archive/compose"
fi

echo 'Installation and package checks passed'
