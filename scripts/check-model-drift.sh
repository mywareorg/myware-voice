#!/bin/sh
# Alarm on model drift: does the mirror still serve the bytes the locks pin?
#
# Why this exists. models.lock was pinned against Hugging Face `resolve/main`, a
# mutable branch tip: on 2026-12-14 upstream re-pushed encoder.int8.onnx (pinned
# 1afbe69c…, served 269c3819…), so `myware-voice model download` could never
# succeed and, because the lock is compiled in, every installed copy stayed
# broken until a new release. The download now starts at our own mirror, one
# immutable revision per package. This script is the alarm that says the mirror
# itself has moved.
#
# Two checks per lock, and they are deliberately unequal:
#
#   base          every file is fetched and hashed against its pin. Any mismatch
#                 or missing file is a HARD FAILURE (`DRIFT:` line, exit 1).
#   fallback_base the same files are fetched from the documented upstream
#                 mirror and reported. It is expected to drift — that is the
#                 whole reason for the mirror — so this NEVER fails the script.
#
# Cost: one full copy of each package (~713 MB) per run. It is meant for a daily
# schedule, not a push hook; see `model-drift-check` in .gitlab-ci.yml.
#
# POSIX sh, curl and sha256sum only. Tested with busybox (alpine) and dash.
set -eu

root=$(cd "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

failed=0

field() {
    # field <lock> <key>: one string value, unquoted.
    sed -n "s/^$2 = \"\(.*\)\"/\1/p" "$1" | head -1
}

manifest() {
    # name<TAB>sha256 pairs, in file order, as fetch-model.sh reads them.
    awk '
        /^\[\[file\]\]/ { n=""; s=""; next }
        /^name = "/    { n=$0; sub(/^name = "/,"",n); sub(/"$/,"",n) }
        /^sha256 = "/  { s=$0; sub(/^sha256 = "/,"",s); sub(/"$/,"",s) }
        n != "" && s != "" { print n " " s; n=""; s="" }
    ' "$1"
}

fetch_and_hash() {
    # fetch_and_hash <base> <name> <dest>: prints the sha256, empty on failure.
    if curl -fsSL --retry 3 --max-time 3600 -o "$3" "$1/$2" 2>/dev/null; then
        sha256sum "$3" | sed 's/ .*//'
    fi
}

check_lock() {
    lock=$1
    base=$(field "$lock" base)
    fallback=$(field "$lock" fallback_base)
    echo "== $lock"
    if [ -z "$base" ]; then
        echo "DRIFT: $lock declares no base"
        failed=1
        return
    fi
    echo "   base     $base"
    echo "   fallback ${fallback:-none}"

    manifest "$lock" > "$work/files"
    if [ ! -s "$work/files" ]; then
        echo "DRIFT: $lock has no [[file]] entries"
        failed=1
        return
    fi

    # The pins, checked against the mirror.
    while read -r name sha; do
        [ -n "$name" ] || continue
        file="$work/$name"
        got=$(fetch_and_hash "$base" "$name" "$file")
        if [ -z "$got" ]; then
            echo "MISSING: $name (not served at $base)"
            failed=1
        elif [ "$got" = "$sha" ]; then
            echo "ok       $name"
        else
            echo "DRIFT: $name pinned $sha got $got"
            failed=1
        fi
        rm -f "$file"
    done < "$work/files"

    # Upstream, reported and never scored.
    if [ -n "$fallback" ]; then
        while read -r name sha; do
            [ -n "$name" ] || continue
            file="$work/$name"
            got=$(fetch_and_hash "$fallback" "$name" "$file")
            if [ -z "$got" ]; then
                echo "upstream absent   $name"
            elif [ "$got" = "$sha" ]; then
                echo "upstream ok       $name"
            else
                echo "upstream drifted  $name pinned $sha got $got"
            fi
            rm -f "$file"
        done < "$work/files"
    fi
}

cd "$root"
for lock in models.lock models-streaming.lock; do
    if [ ! -f "$lock" ]; then
        echo "DRIFT: $lock is missing"
        failed=1
        continue
    fi
    check_lock "$lock"
done

if [ "$failed" -ne 0 ]; then
    echo
    echo "model drift: the mirror does not serve the bytes these locks pin."
    echo "Fix the mirror (re-upload the pinned revision), or publish a new lock"
    echo "version and re-pin — never re-pin against bytes nobody has verified."
    exit 1
fi

echo
echo "locks and mirror agree"
