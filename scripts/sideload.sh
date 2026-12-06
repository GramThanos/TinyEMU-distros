#!/usr/bin/env bash
# scripts/sideload.sh <recipe_dir> <rootfs_dir>
#
# Libraries a distro doesn't package, added to a rootfs at build time from a
# pack under packs/ that the recipe names:
#
#   sideload:
#     wheels: packs/agentic/wheels.txt   pure-Python wheels, "<url> <sha256>" per
#                                        line, unpacked into
#                                        /usr/local/lib/python3.N/dist-packages
#     node: packs/agentic/node           a package.json + package-lock.json,
#                                        installed with `npm ci` into
#                                        /usr/local/lib/node_modules
#
# Both run on the builder, not in the guest's chroot, so they need no emulation
# and leave no pip or npm in the image (the guest has no network anyway). That
# only works for code that doesn't depend on the guest's CPU: a wheel must be
# py3-none-any, and npm runs with --ignore-scripts and --omit=optional, so no
# native addon gets in. Everything is pinned (sha256, the lockfile's integrity).
#
# /node_modules links to /usr/local/lib/node_modules: Node looks for packages in
# every node_modules folder above a script, and ES modules (`import`) look only
# there (not NODE_PATH), so this one link serves scripts anywhere, while a
# project's own node_modules still comes first.
set -euo pipefail
recipe_dir="$1"; work="$2"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/.." && pwd)"
yq() { python3 "$here/recipe.py" "$recipe_dir/recipe.yml" "$1" 2>/dev/null || true; }

wheels="$(yq sideload.wheels)"
node="$(yq sideload.node)"
arch="$(yq arch)"

if [ -n "$wheels" ]; then
  list="$root/$wheels"
  [ -f "$list" ] || { echo "!! sideload.wheels: no $list"; exit 1; }
  pyver="$(cd "$work/usr/lib" && ls -d python3.[0-9]* 2>/dev/null | sort -V | tail -1)"
  [ -n "$pyver" ] || { echo "!! sideload.wheels: the rootfs has no /usr/lib/python3.N (install python3 first)"; exit 1; }
  site="$work/usr/local/lib/$pyver/dist-packages"
  mkdir -p "$site"
  tmp="$(mktemp -d)"
  grep -v '^\s*\(#\|$\)' "$list" | while read -r url sha; do
    name="${url##*/}"
    case "$name" in *-py3-none-any.whl|*-py2.py3-none-any.whl) ;;
      *) echo "!! sideload.wheels: $name isn't a pure-Python (py3-none-any) wheel"; exit 1 ;; esac
    echo "-- wheel $name"
    curl -fsSL "$url" -o "$tmp/$name"
    got="$(sha256sum "$tmp/$name" | cut -d' ' -f1)"
    [ "$got" = "$sha" ] || { echo "!! $name: sha256 is $got, the pack pins $sha"; exit 1; }
    python3 - "$tmp/$name" "$site" <<'EOF'
import sys, zipfile
whl, site = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(whl) as z:
    names = z.namelist()
    if any(n.split('/')[0].endswith('.data') for n in names):
        sys.exit('!! %s has a .data folder (scripts or headers), which sideload.sh does not install' % whl)
    z.extractall(site)
    info = next(n.split('/')[0] for n in names if n.split('/')[0].endswith('.dist-info'))
with open('%s/%s/INSTALLER' % (site, info), 'w') as f:
    f.write('sideload\n')
EOF
  done
  rm -rf "$tmp"
  # The guest's disk is streamed and its writes don't last, so compile here
  # rather than at every first import on a software CPU.
  bash "$here/binfmt.sh" "$arch" && chroot "$work" python3 -m compileall -q "/usr/local/lib/$pyver/dist-packages" >/dev/null \
    || echo "!! could not byte-compile the wheels (they still work, slower to import the first time)"
fi

if [ -n "$node" ]; then
  dir="$root/$node"
  [ -f "$dir/package-lock.json" ] || { echo "!! sideload.node: no $dir/package-lock.json"; exit 1; }
  command -v npm >/dev/null || { echo "!! sideload.node needs npm on the builder (rebuild it: docker compose build builder)"; exit 1; }
  echo "-- npm ci $node -> /usr/local/lib/node_modules"
  dest="$work/usr/local/lib"
  mkdir -p "$dest"
  cp "$dir/package.json" "$dir/package-lock.json" "$dest/"
  # The builder's Node may be older than the guest's: engines only warn.
  (cd "$dest" && npm ci --omit=optional --omit=dev --ignore-scripts --no-audit --no-fund --loglevel=error)
  ln -sfn usr/local/lib/node_modules "$work/node_modules"
  echo "-- $(ls "$dest/node_modules" | grep -vc '^\.') packages in /usr/local/lib/node_modules"
fi
