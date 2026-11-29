#!/usr/bin/env bash
# Build the portable Linux tarball under its publish name.
#
# The publish name is the contract with the download page and the release
# handler: it is `voice-linux-x86_64.tar.gz`, with no version in it, because
# every release replaces the same object. The version still appears inside the
# archive, in the directory a user extracts and runs `./install.sh` from.
#
# A `.sha256` sidecar is written beside it in `sha256sum` format, so the pair can
# be checked with `sha256sum -c voice-linux-x86_64.tar.gz.sha256`.
#
# Both the CI `linux-release` job and a local release build call this script, so
# there is one place the name is written and no rename at publish time.
#
# The licence public key is compiled in from `src/licence.rs`, with
# `MYWARE_VOICE_LICENCE_PUBKEY` as an override. The build prints which one it
# baked, by its first 8 hex characters, and checks the binary carries it: only
# the public half is ever printed.
#
# Usage:
#   ./scripts/package-linux.sh               # build the workspace, then package
#   ./scripts/package-linux.sh --skip-build  # package an existing target/release
#
# Output:
#   dist/voice-linux-x86_64.tar.gz
#   dist/voice-linux-x86_64.tar.gz.sha256
set -euo pipefail

# The publish name, exactly. Changing this line changes what the download page
# must link to; it is deliberately the only place the name is spelled.
package="voice-linux-x86_64.tar.gz"

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build=1

usage() {
    sed -n '2,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --skip-build) build=0; shift ;;
        -h | --help) usage; exit 0 ;;
        *)
            echo "unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

cd "$repo"

# Which licence public key this build bakes.
#
# The public half of the store's keypair is committed in src/licence.rs, so the
# tarball can grant Pro without MYWARE_VOICE_LICENCE_PUBKEY being set anywhere.
# Naming it is for a rotator checking an artefact: the key is inside the binary
# and cannot be read off a download. Only the public half is ever printed.
committed_pubkey="$(sed -n '/^pub const LICENCE_PUBKEY_DEFAULT/,/;/p' src/licence.rs |
    grep -oE '[0-9a-f]{64}' | head -1)"
[ -n "$committed_pubkey" ] || {
    echo "cannot read LICENCE_PUBKEY_DEFAULT from src/licence.rs" >&2
    exit 1
}

version="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)"
[ -n "$version" ] || {
    echo "no version in Cargo.toml" >&2
    exit 1
}

# The folder inside the tarball keeps the version: it is what the README tells a
# user to `cd` into, and two extracted releases must not collide.
stage_name="myware-voice-$version-linux-x64"
dist="$repo/dist"
stage="$dist/$stage_name"

if [ "$build" = "1" ]; then
    if [ "${MYWARE_VOICE_LICENCE_PUBKEY+set}" = "set" ]; then
        [ -n "$MYWARE_VOICE_LICENCE_PUBKEY" ] || {
            echo "MYWARE_VOICE_LICENCE_PUBKEY is set but empty, and a build with an empty key verifies nothing; unset it to use the committed default" >&2
            exit 1
        }
        licence_pubkey="$MYWARE_VOICE_LICENCE_PUBKEY"
        echo "Baking MYWARE_VOICE_LICENCE_PUBKEY from the environment (${licence_pubkey:0:8}...)"
    else
        licence_pubkey="$committed_pubkey"
        echo "Baking the committed default licence public key (${licence_pubkey:0:8}...); MYWARE_VOICE_LICENCE_PUBKEY is not set"
    fi

    cargo build --release --workspace --locked

    # The key is a string constant, so it is literally in the binary. Checked
    # rather than assumed: a build that silently dropped it is exactly the bug
    # this replaces, and it is invisible from the outside.
    if ! grep -qaF "$licence_pubkey" target/release/myware-voice; then
        echo "target/release/myware-voice does not contain licence key ${licence_pubkey:0:8}..., so the build did not bake it" >&2
        exit 1
    fi
else
    echo "Not rebuilding (--skip-build): the licence key in target/release is whatever was built last"
fi

# The runtime is a download, not a build product, but the tarball is incomplete
# without it: the daemon resolves the .so files from beside itself.
if [ ! -f "$repo/vendor/sherpa/lib/libsherpa-onnx-c-api.so" ]; then
    "$repo/scripts/fetch-sherpa.sh"
fi

for binary in myware-voice myware-voice-daemon myware-voice-settings myware-voice-overlay; do
    [ -x "target/release/$binary" ] || {
        echo "missing target/release/$binary; build the whole workspace" >&2
        exit 1
    }
done

rm -rf "$stage"
mkdir -p "$stage/systemd"

cp target/release/myware-voice target/release/myware-voice-daemon \
    target/release/myware-voice-settings target/release/myware-voice-overlay "$stage/"
# sherpa-onnx and onnxruntime stay together: $ORIGIN rpath.
cp -R vendor/sherpa/lib "$stage/lib"
cp -R packaging/hicolor "$stage/hicolor"
cp packaging/myware-voice.desktop packaging/PKGBUILD "$stage/"
cp packaging/systemd/myware-voice.service "$stage/systemd/"
# install.sh looks for the binaries beside itself, which is how the extracted
# folder is laid out; uninstall.sh and the docs come along for the ride.
cp scripts/install.sh scripts/uninstall.sh README.md LICENSE CONTRIBUTING.md \
    models.lock models-streaming.lock sherpa.lock "$stage/"

rm -f "$dist/$package" "$dist/$package.sha256"
tar -czf "$dist/$package" -C "$dist" "$stage_name"

# Written from inside dist so the sidecar names the archive by basename, which is
# what `sha256sum -c` expects after both files are downloaded into one folder.
(cd "$dist" && sha256sum "$package" >"$package.sha256")

echo "$dist/$package"
echo "$dist/$package.sha256"
cat "$dist/$package.sha256"
