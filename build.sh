#!/bin/sh
set -eu
cd "$(dirname "$0")"
root=$(pwd)
stage=$(mktemp -d "${TMPDIR:-/tmp}/smart5g.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
cp -R module "$stage/module"
(
    cd "$stage/module"
    for required in service.sh uninstall.sh webctl.sh post-fs-data.sh bin/common.sh bin/radio.sh bin/policy.sh bin/netmode.sh; do
        test -f "$required" || { echo "Missing $required" >&2; exit 1; }
    done
    find . -type f \( -name '*.sh' -o -name '*.prop' -o -name '*.template' -o -name '*.md' \) -exec sh -ec '
        cr=$(printf "\r")
        for file do
            sed "s/${cr}\$//" "$file" > "$file.lf"
            mv "$file.lf" "$file"
            case "$file" in *.sh) sh -n "$file"; chmod 755 "$file" ;; esac
        done
    ' sh {} +
    zip -qr ../module.zip . -x '*.bak*' '*.zip' '*.git*'
)
version=$(sed -n 's/^version=//p' "$stage/module/module.prop")
out="$root/smart5g-$version.zip"
mv "$stage/module.zip" "$out"
printf 'built: %s\n' "$out"
