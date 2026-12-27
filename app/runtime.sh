#!/bin/bash
# Gets unkernel, the Linux that Claude Code runs in, into web/runtime. Pinned, and checked against the hashes below.
# Claude Code itself is not here: each phone gets it from Anthropic.
set -euo pipefail
cd "$(dirname "$0")"
version=0.3.0-261211-8c60aa6
integrity=jT9F0JIsmmdXmi2217tgIWDaE5HtquEUkrlj8mhFLBdKhTqlXebkZUqVgoavG6YUThvKMOQB9dnZreEOrpn+8g==
alpine=562fe5903b78ff621cb06ba89c16a07a62eb951fbbad3a2873975a09541c28bc
out=web/runtime
[ "$(cat $out/.version 2>/dev/null)" = "$version $alpine" ] && exit 0
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
curl -fsSL -o "$work/p.tgz" "https://registry.npmjs.org/unkernel/-/unkernel-$version.tgz" &
curl -fsSL -o "$work/alpine.erofs" "https://github.com/pithings/unkernel/releases/download/v$version/alpine.erofs" &
wait
[ "$(openssl dgst -sha512 -binary "$work/p.tgz" | base64 | tr -d '\n')" = "$integrity" ] || { echo "unkernel's package has another hash" >&2; exit 1; }
[ "$(shasum -a 256 "$work/alpine.erofs" | cut -d' ' -f1)" = "$alpine" ] || { echo "unkernel's Alpine image has another hash" >&2; exit 1; }
tar -xzf "$work/p.tgz" -C "$work"
rm -rf $out; mkdir -p $out/_chunks
d="$work/package"
cp "$d/dist/web.mjs" "$d/dist/unkernel.wasm" "$work/alpine.erofs" $out/
cp "$d"/dist/_chunks/{core,rolldown-runtime}.mjs $out/_chunks/
cp "$d"/LICENSE* "$d"/THIRD-PARTY.md $out/
echo "$version $alpine" > $out/.version
