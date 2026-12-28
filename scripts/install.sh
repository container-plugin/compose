#!/bin/sh
set -eu

case "${1-}:$#" in
    install:3|uninstall:3) ;;
    *) echo "Usage: $0 install PRODUCTS PLUGIN_DIR | uninstall '' PLUGIN_DIR" >&2; exit 2 ;;
esac
action=$1
products=$2
case "$3" in
    ''|/|.) echo 'Provide a plugin directory with PLUGIN_DIR' >&2; exit 2 ;;
    /*) plugins=$3 ;;
    *) plugins=$PWD/$3 ;;
esac

if [ "$action" = install ]; then
    if [ -z "$products" ]; then
        echo 'Provide the Swift build products directory' >&2
        exit 2
    fi
    case "$products" in
        /*) ;;
        *) products=$PWD/$products ;;
    esac
    repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
    umask 022
    mkdir -p "$plugins"
elif [ ! -d "$plugins" ]; then
    exit 0
fi
plugins=$(CDPATH='' cd -- "$plugins" && pwd -P)
if [ "$plugins" = / ]; then
    echo 'Provide a plugin directory with PLUGIN_DIR' >&2
    exit 2
fi

exec 9< "$plugins"
lockf 9
destination=$plugins/compose
previous=$plugins/.compose-previous
owner=container-plugin/compose

require_owned() {
    if [ -L "$1" ] || { [ -e "$1" ] &&
        { [ ! -d "$1" ] || [ -L "$1/.owner" ] || [ ! -f "$1/.owner" ] ||
            [ "$(cat "$1/.owner")" != "$owner" ]; }; }; then
        echo "Refusing to modify an unmanaged plugin at $1" >&2
        exit 1
    fi
}

require_owned "$destination"
require_owned "$previous"
if [ -d "$previous" ] && [ ! -e "$destination" ]; then
    mv "$previous" "$destination"
fi
if [ "$action" = uninstall ] && [ ! -d "$destination" ]; then
    exit 0
fi

staging=$(mktemp -d "$plugins/.compose-install.XXXXXXXX")
cleanup() {
    if [ -d "$previous" ] && [ ! -e "$destination" ] && [ ! -L "$destination" ]; then
        mv "$previous" "$destination" || :
    fi
    rm -rf "$staging"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
if [ -d "$previous" ]; then
    mv "$previous" "$staging/obsolete"
fi

case "$action" in
    install)
        mkdir -p "$staging/compose/bin" "$staging/compose/Licenses"
        install -m 755 "$products/compose" "$staging/compose/bin/compose"
        install -m 644 "$repo/plugin/config.toml" "$repo/NOTICE" "$staging/compose/"
        for module in ContainerCompose_ComposeKit swift-json-schema_JSONSchema \
            SwiftProtobuf_SwiftProtobuf swift-crypto_CCryptoBoringSSL swift-crypto_CCryptoBoringSSLShims \
            swift-crypto_Crypto swift-crypto_CryptoBoringWrapper swift-crypto_CryptoExtras \
            swift-nio-ssl_NIOSSL swift-nio_NIOPosix swift-nio__NIOFileSystem; do
            bundle=$products/$module.bundle
            resources=$bundle/Contents/Resources
            if [ ! -d "$resources" ]; then resources=$bundle; fi
            case "$module" in
                ContainerCompose_ComposeKit) set -- compose-spec.json ;;
                swift-json-schema_JSONSchema)
                    set -- schema.json applicator.json content.json core.json format-annotation.json \
                        meta-data.json unevaluated.json validation.json
                    ;;
                *) set -- PrivacyInfo.xcprivacy ;;
            esac
            for name do
                resource=$resources/$name
                if [ ! -f "$resource" ] || [ ! -s "$resource" ]; then
                    echo "Missing build resource $resource" >&2
                    exit 1
                fi
            done
            cp -RP "$bundle" "$staging/compose/bin/"
        done
        linked_resource=$(find "$staging/compose/bin" -type l -print -quit)
        if [ -n "$linked_resource" ]; then
            echo "Refusing to package a symbolic link at $linked_resource" >&2
            exit 1
        fi
        xcrun swift-stdlib-tool --copy --scan-executable "$products/compose" \
            --platform macosx --destination "$staging/compose/bin"
        cp -R "$repo/Licenses/." "$staging/compose/Licenses/"
        printf '%s\n' "$owner" > "$staging/compose/.owner"
        chmod -R a+rX "$staging/compose"
        printf 'services: {check: {image: alpine}}\n' | (
            cd "$staging"
            env -i PATH=/usr/bin:/bin "$staging/compose/bin/compose" -p installcheck -f - config -q
        )
        if [ -d "$destination" ]; then mv "$destination" "$previous"; fi
        mv "$staging/compose" "$destination"
        if [ -d "$previous" ]; then mv "$previous" "$staging/replaced"; fi
        echo "Installed $destination/bin/compose"
        ;;
    uninstall)
        mv "$destination" "$staging/removed"
        echo "Removed $destination"
        ;;
esac
