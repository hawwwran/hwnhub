#!/usr/bin/env bash
# Publish a signed Chrome extension (CRX) into the hwnhub channel.
#
# The Chrome counterpart of publish-apk.sh. Takes a CRX that is already packed
# and signed with the extension's own key (lib/crx.py pack, or Chrome's
# --pack-extension), makes it the only version of that extension under
# chrome/<app-id>/ on gh-pages, writes the update manifest Chrome reads beside
# it, re-renders the landing page and commits.
#
# Usage:
#   publish-crx.sh \
#     --crx           /path/to/tasket-0.2.0.crx \
#     --app-id        com.hawwwran.tasket \
#     --app-name      "Tasket" \
#     --version       0.2.0 \
#     --extension-id  <the 32 letters the extension's key gives it> \
#     [--push]
#
# The extension's manifest.json has to name the update manifest as its
# update_url, https://hawwwran.github.io/hwnhub/chrome/<app-id>/updates.xml:
# Chrome looks for updates only there. That address, like the extension id,
# must never change once a version is out.
#
# By default the script stops before pushing. Pass --push to publish for real.

set -u

HWNHUB_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/channel.sh
. "$HWNHUB_REPO_DIR/lib/channel.sh" || { echo "error: lib/channel.sh missing: run from a hwnhub clone" >&2; exit 1; }

# GitHub refuses a file over 100 MB in a push.
MAX_CRX_BYTES=$((95 * 1024 * 1024))

CRX=""
APP_ID=""
APP_NAME=""
VERSION=""
EXTENSION_ID=""
PUSH=0

while [ $# -gt 0 ]; do
    case "$1" in
        --crx|--app-id|--app-name|--version|--extension-id)
            [ $# -ge 2 ] || die "$1 needs a value" ;;
    esac
    case "$1" in
        --crx)           CRX="$2";          shift 2 ;;
        --app-id)        APP_ID="$2";       shift 2 ;;
        --app-name)      APP_NAME="$2";     shift 2 ;;
        --version)       VERSION="$2";      shift 2 ;;
        --extension-id)  EXTENSION_ID="$2"; shift 2 ;;
        --push)          PUSH=1;            shift   ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -n "$CRX" ]          || die "--crx is required"
[ -n "$APP_ID" ]       || die "--app-id is required"
[ -n "$APP_NAME" ]     || die "--app-name is required"
[ -n "$VERSION" ]      || die "--version is required (no leading v)"
[ -n "$EXTENSION_ID" ] || die "--extension-id is required (python3 lib/crx.py id <key.pem>)"

[ -f "$CRX" ] || die "CRX not found: $CRX"
# The app id becomes part of paths on gh-pages and of the update URL.
[[ "$APP_ID" =~ ^[A-Za-z][A-Za-z0-9_-]*(\.[A-Za-z][A-Za-z0-9_-]*)+$ ]] \
    || die "not a reverse-DNS app id: $APP_ID"
[[ "$EXTENSION_ID" =~ ^[a-p]{32}$ ]] || die "not a Chrome extension id: $EXTENSION_ID"
# Chrome's own rule: one to four numbers from 0 to 65535, without leading zeros.
python3 -I - "$VERSION" <<'PYEOF' || die "not a Chrome extension version: $VERSION"
import re
import sys
parts = sys.argv[1].split(".")
sys.exit(0 if 1 <= len(parts) <= 4
         and all(re.fullmatch(r"0|[1-9][0-9]*", p) and int(p) <= 65535 for p in parts) else 1)
PYEOF
[ -f "$HWNHUB_REPO_DIR/templates/index.html.tmpl" ] \
    || die "must be run from a hwnhub clone (templates/ missing)"

for cmd in git python3 openssl; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not on PATH: $cmd"
done

# Absolute: the script changes into the gh-pages worktree further down.
CRX="$(cd "$(dirname "$CRX")" && pwd)/$(basename "$CRX")"
UPDATE_PATH="chrome/$APP_ID/updates.xml"
UPDATE_URL="${HWNHUB_REMOTE_URL}${UPDATE_PATH}"

info "Checking the CRX..."
FACTS=$(python3 -I "$HWNHUB_REPO_DIR/lib/crx.py" inspect "$CRX") || die "the CRX does not pass (see above)"
crx_fact() { python3 -I -c 'import json, sys; print(json.loads(sys.argv[1])[sys.argv[2]])' "$FACTS" "$1"; }
CRX_ID=$(crx_fact id)
CRX_VERSION=$(crx_fact version)
CRX_UPDATE_URL=$(crx_fact update_url)

# The id comes from the signing key: a package signed with another key is
# another extension, which Chrome never takes as an update of this one.
[ "$CRX_ID" = "$EXTENSION_ID" ] \
    || die "the CRX is signed for the extension $CRX_ID, not $EXTENSION_ID: is it packed with the extension's key?"
[ "$CRX_VERSION" = "$VERSION" ] || die "the CRX says version $CRX_VERSION, not $VERSION"
[ "$CRX_UPDATE_URL" = "$UPDATE_URL" ] \
    || die "the extension's update_url is '${CRX_UPDATE_URL}', not $UPDATE_URL: installed copies would never see an update"
[ "$(stat -c %s "$CRX")" -le "$MAX_CRX_BYTES" ] \
    || die "the CRX is over $((MAX_CRX_BYTES / 1024 / 1024)) MB, more than GitHub takes in one file"
CRX_SHA256=$(sha256sum "$CRX" | cut -d' ' -f1)
ok "$EXTENSION_ID $VERSION, signed with the extension's key"

WORK=$(mktemp -d)

cleanup() {
    channel_close_worktree
    rm -rf "$WORK"
}
trap cleanup EXIT

channel_open_worktree "$WORK/gh-pages"
cd "$WORKTREE" || die "cannot enter $WORKTREE"

# Chrome installs a version only when it is higher than the one it has, so an
# older one would never arrive, and a different package under the published
# version would reach only new installs.
python3 -I - "$APP_ID" "$EXTENSION_ID" "$VERSION" "$CRX_SHA256" <<'PYEOF' || die "this CRX cannot follow the published one (see above)"
import hashlib
import json
import sys
from pathlib import Path

app_id, ext_id, version, sha256 = sys.argv[1:5]
path = Path("apps.json")
apps = json.loads(path.read_text() or "[]") if path.exists() else []
published = next((a for a in apps if a["app_id"] == app_id and a.get("kind") == "chrome"), None)
if published is None:
    sys.exit(0)


def key(v):
    parts = [int(p) for p in v.split(".")]
    return parts + [0] * (4 - len(parts))


if published["extension_id"] != ext_id:
    print(f"  {app_id} is published as the extension {published['extension_id']}; every "
          f"installed copy keeps that id", file=sys.stderr)
    sys.exit(1)
if key(version) < key(published["version"]):
    print(f"  {version} is older than the published {published['version']}", file=sys.stderr)
    sys.exit(1)
if key(version) == key(published["version"]):
    served = Path(published["crx"])
    if not served.is_file() or hashlib.sha256(served.read_bytes()).hexdigest() != sha256:
        print(f"  {published['version']} is published with other contents: this CRX needs a "
              f"higher version", file=sys.stderr)
        sys.exit(1)
PYEOF

info "Placing the CRX..."
mkdir -p "chrome/$APP_ID"
# Only the latest version is served.
rm -f "chrome/$APP_ID/$APP_ID"-*.crx
CRX_NAME="$APP_ID-$VERSION.crx"
cp "$CRX" "chrome/$APP_ID/$CRX_NAME" || die "failed to copy the CRX"

# Chrome's update manifest (gupdate, protocol 2.0). Chrome 158 installed an
# update whose hash_sha256 did not match: what it checks is the signature with
# the extension's key. The hash stays for anyone else who reads the manifest.
python3 -I - "$EXTENSION_ID" "${HWNHUB_REMOTE_URL}chrome/$APP_ID/$CRX_NAME" "$VERSION" "$CRX_SHA256" \
    > "$UPDATE_PATH" <<'PYEOF' || die "failed to write the update manifest"
import sys
from xml.sax.saxutils import quoteattr

ext_id, codebase, version, sha256 = sys.argv[1:5]
print("<?xml version='1.0' encoding='UTF-8'?>")
print("<gupdate xmlns='http://www.google.com/update2/response' protocol='2.0'>")
print(f"  <app appid={quoteattr(ext_id)}>")
print(f"    <updatecheck codebase={quoteattr(codebase)} version={quoteattr(version)} "
      f"hash_sha256={quoteattr(sha256)} />")
print("  </app>")
print("</gupdate>")
PYEOF
ok "$UPDATE_PATH names $CRX_NAME"

channel_register_app chrome "$APP_ID" "$APP_NAME" "$VERSION" \
    "extension_id=$EXTENSION_ID" "crx=chrome/$APP_ID/$CRX_NAME" "update_url=$UPDATE_URL"

channel_copy_icons
channel_render_index

channel_commit "Publish ${APP_ID} extension ${VERSION}"

echo ""
info "Channel state after this publish:"
echo -e "  Landing page    : ${CYAN}${HWNHUB_REMOTE_URL}${NC}"
echo -e "  Update manifest : ${CYAN}${UPDATE_URL}${NC}"
echo -e "  CRX             : ${CYAN}${HWNHUB_REMOTE_URL}chrome/${APP_ID}/${CRX_NAME}${NC}"
echo -e "  Extension id    : ${CYAN}${EXTENSION_ID}${NC}"
echo ""

channel_push "$PUSH"
