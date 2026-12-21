#!/bin/sh
# Build the optional Fire Code comparison arm in scratch space, never in the checkout.
set -eu
: "${SWE_HOME:?absolute scratch directory}" "${FIRE_REPO:?Fire checkout}" "${FIREC:?absolute path to native Fire compiler}" "${SWE_BUILDER:?Debian bookworm amd64 build image}"
base=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "$SWE_HOME/build-fire.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
rev=48b8861f8678e4a83241073a393de05491983d67
git -C "$FIRE_REPO" archive "$rev" harness runtime examples/tools VERSION > "$work/src.tar"
cd "$work"
tar -xf src.tar
kit=fire-tools-0.0.3.12-linux-x64
printf '%s  %s\n' 0ef9f6164a32be011b5d4f52932f59bc7b6ef6882deeaf241eae7e60aff3b1e8 "$SWE_HOME/$kit.tar.gz" | shasum -a 256 -c -
tar -xzf "$SWE_HOME/$kit.tar.gz"
cp "$base/fire_linux.c" .
# Allow the same request ceiling as the other clients. No prompt or solve edits.
export LC_ALL=C
sed '/^[[:blank:]]*--/d; s/setting("FIRE_CODE_LIMIT", 12, 1, 12)/setting("FIRE_CODE_LIMIT", 12, 1, 65)/' harness/*.fire > code.fire
"$FIREC" --linux-x64 --system < code.fire > code.o
sed '/^-- Use cJSON/,$d' harness/base.fire > base.fire
nav=examples/tools/nav
cat base.fire runtime/tools/sys_linux.fire examples/tools/fault.fire examples/tools/tree.fire \
    "$nav/rank.fire" "$nav/index.fire" "$nav/query.fire" "$nav/climb.fire" examples/tools/fnav.fire > nav.fire
"$FIREC" --linux-x64 --system < nav.fire > nav.o
docker run --rm --network none --platform linux/amd64 -v "$work:/build" -w /build \
    --entrypoint sh "$SWE_BUILDER" -ec '
    cc -Os runtime/deadline.c -o fire-deadline
    cc -O3 nav.o runtime/tools/linux_sys.c -pthread -o fnav
    cp -L /usr/lib/x86_64-linux-gnu/libcjson.so.1 .
    cc -Os -Wall -Wextra code.o runtime/http.c fire_linux.c -lcurl -lcjson -lcrypto \
        -Wl,--wrap=open,--wrap=openat,--wrap=fstat,-rpath,\$ORIGIN -o code
    ./code --help >/dev/null 2>&1'
cp code fire-deadline fnav libcjson.so.1 "$kit/"
[ ! -e "$SWE_HOME/firecode" ] || { echo 'Use a new SWE_HOME or move the existing firecode directory.' >&2; exit 1; }
mv "$kit" "$SWE_HOME/firecode"
