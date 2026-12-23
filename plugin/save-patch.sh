#!/bin/sh
# Saves edits made in build/rojo/plugin/src into rojo.patch. Run this before
# build.sh, which starts from Rojo's own files and applies rojo.patch again.
set -e
cd "$(dirname "$0")"
(cd build/rojo && git add -N plugin/src && git diff -- plugin/src) > build/new.patch
mv build/new.patch rojo.patch
grep '^+++' rojo.patch
