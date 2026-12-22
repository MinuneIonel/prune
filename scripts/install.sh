#!/bin/zsh
# Builds Prune (scripts/bundle.sh) and copies Prune.app to /Applications, or to ~/Applications when
# /Applications isn't writable. Never uses sudo.
#
#   scripts/install.sh               build, then install
#   scripts/install.sh --no-build    install the existing build/Prune.app
#   scripts/install.sh --dry-run     print what would happen, change nothing
#   scripts/install.sh --dest DIR    install into DIR instead (e.g. a temp folder to try it out)
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
APP_NAME="Prune.app"
OUT="${OUT_DIR:-$ROOT/build}"   # same variable as bundle.sh
SOURCE="$OUT/$APP_NAME"
BUILD=1
DRY_RUN=0
DEST=""

while (( $# )); do
  case "$1" in
    --no-build) BUILD=0 ;;
    --dry-run) DRY_RUN=1 ;;
    --dest) shift; DEST="${1:?--dest needs a folder}" ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

run() {
  if (( DRY_RUN )); then print -r -- "would run: $*"; else "$@"; fi
}

if [[ -z "$DEST" ]]; then
  if [[ -w /Applications ]]; then DEST=/Applications; else DEST="$HOME/Applications"; fi
fi
TARGET="$DEST/$APP_NAME"

if (( BUILD )); then
  run "$ROOT/scripts/bundle.sh"
fi
if (( ! DRY_RUN )) && [[ ! -d "$SOURCE" ]]; then
  echo "No $SOURCE — run without --no-build first." >&2
  exit 1
fi

# Refuse to replace a copy that is running (quit it from its menu bar item first).
# Compares executable paths only (`comm`): searching whole command lines would also find the search itself.
RUNNING=$'\n'"$(ps -axo comm=)"
if [[ "$RUNNING" == *$'\n'"$TARGET/Contents/MacOS/"* ]]; then
  echo "Prune is running from $TARGET — quit it first (menu bar icon → Quit)." >&2
  exit 1
fi

if [[ ! -d "$DEST" ]]; then
  run mkdir -p "$DEST"
fi
if [[ -e "$TARGET" ]]; then
  # Only ever replace an existing Prune bundle, nothing else that happens to have the name.
  existing_exec="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$TARGET/Contents/Info.plist" 2>/dev/null || true)"
  if [[ "$existing_exec" != "Prune" ]]; then
    echo "$TARGET exists but isn't a Prune build; not touching it." >&2
    exit 1
  fi
  run rm -rf "$TARGET"
fi
run ditto "$SOURCE" "$TARGET"
# Built locally, so it carries no quarantine flag; clear it anyway in case build/ was copied from elsewhere.
run xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true

if (( DRY_RUN )); then print "Dry run: nothing was changed. Would install $TARGET"; exit 0; fi
print "Installed $TARGET"
print "Command line tool: $OUT/majortom (copy it onto your PATH if you want it, e.g. ~/.local/bin)."
print "First run: open it, grant Full Disk Access in System Settings → Privacy & Security if you want the Trash and"
print "app Containers measured, and check Settings → Projects / External."
