#!/bin/sh
# Builds RojoGitHub.rbxm: the official Rojo Studio plugin plus GitHub sync.
# Downloads Rojo's source (MPL-2.0) once into build/, then applies rojo.patch.
set -e
cd "$(dirname "$0")"
VERSION=v7.8.1 # must match `rojo --version`
if [ ! -d build/rojo ]; then
	git clone -q --depth 1 --branch "$VERSION" https://github.com/rojo-rbx/rojo.git build/rojo
	(cd build/rojo && git submodule -q update --init --depth 1 -- plugin/Packages)
fi
(cd build/rojo && git reset -q && git checkout -q -- plugin/src && git clean -qfd plugin/src && git apply ../../rojo.patch)
cat > build/plugin.project.json <<'JSON'
{
  "name": "Rojo",
  "tree": {
    "$path": "rojo/plugin.project.json",
    "GitHub": { "$path": "../src" }
  }
}
JSON
rojo build build/plugin.project.json -o RojoGitHub.rbxm
