#!/bin/sh
# Fetch the model, build, install to /Applications, and pre-compile the model so the first dictation isn't a ~5 minute wait.
# The install never destroys the working copy: the new bundle is staged inside /Applications first, swapped in with two
# same-volume renames, and the previous install is kept as a rolling backup at Buddadawg.app.backup (restore it by hand).
set -eu
cd "$(dirname "$0")/.."
APP="/Applications/Buddadawg.app"
BACKUP="/Applications/Buddadawg.app.backup"
STAGING="/Applications/.Buddadawg.installing"

./scripts/fetch_models.sh
./scripts/bundle.sh

# Stage the complete copy beside the live app first: if this fails nothing in /Applications has changed yet,
# and the renames below are same-volume, so the app path never holds a half-copied bundle.
rm -rf "$STAGING"  # only ever a leftover of our own interrupted copy, never a real install
cp -R build/Buddadawg.app "$STAGING"

pkill -x Buddadawg 2>/dev/null || true
if [ -e "$APP" ]; then
  rm -rf "$BACKUP"  # two versions old as of now: the current app is about to take its place
  mv "$APP" "$BACKUP"
fi
mv "$STAGING" "$APP"

echo "Pre-compiling the model for the Neural Engine (only slow the first time)…"
# Pre-compiling is a warm-up, not a gate: the model also compiles lazily on first use and the app reports model
# errors in its own menu, so a failure here warns and still relaunches rather than stranding the install.
if ! "$APP/Contents/MacOS/Buddadawg" --precompile; then
  echo "install.sh: warning: pre-compile failed; the first dictation may be slow and the app menu may show a model error." >&2
  [ ! -e "$BACKUP" ] || echo "install.sh: the previous version is still at $BACKUP if the new one turns out broken." >&2
fi
open "$APP"
