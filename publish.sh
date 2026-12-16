#!/usr/bin/env bash
# Publish a signed Flatpak build into the hwnhub channel.
#
# Drives every step between "I have an app source tree and a manifest" and
# "users see an update in GNOME Software": runs flatpak-builder into a fresh
# archive-z2 OSTree repo, signs it, merges the new objects into the channel's
# gh-pages branch, regenerates the AppStream summary + landing page, then
# pushes.
#
# Usage:
#   publish.sh \
#     --source-dir   /path/to/app/checkout \
#     --manifest     io.github.hawwwran.flatpal.dev.yaml \
#     --app-id       io.github.hawwwran.flatpal \
#     --app-name     "Flatpal" \
#     --version      0.2.1 \
#     --gpg-key      <KEYID> \
#     [--prebuilt-repo /tmp/some-built-repo] \
#     [--branch stable] \
#     [--dev] \
#     [--push]
#
# By default the script stops before pushing, leaving the worktree in place so
# the user can inspect the diff. Pass --push to publish for real.
#
# --dev publishes into hwnhub-dev instead: a second OSTree repo, in dev/ of the
# site, for dev builds of the same app IDs that only the owner installs (an
# app built with Tasket's widget picker, for one). It is listed in dev/apps.json
# and on hwnhub-dev's own page, dev/index.html, not on hwnhub's.

set -u

HWNHUB_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/channel.sh
. "$HWNHUB_REPO_DIR/lib/channel.sh" || { echo "error: lib/channel.sh missing: run from a hwnhub clone" >&2; exit 1; }

HWNHUB_ICON_URL="${HWNHUB_REMOTE_URL}icons/hwnhub-icon-128x128.png"
HWNHUB_HOMEPAGE="https://github.com/hawwwran/hwnhub"

# ----- args ------------------------------------------------------------------

SOURCE_DIR=""
MANIFEST=""
APP_ID=""
APP_NAME=""
VERSION=""
GPG_KEY=""
PREBUILT_REPO=""
BRANCH="stable"
DEV=0
PUSH=0

while [ $# -gt 0 ]; do
    case "$1" in
        --source-dir|--manifest|--app-id|--app-name|--version|--gpg-key|--prebuilt-repo|\
        --branch)
            [ $# -ge 2 ] || die "$1 needs a value" ;;
    esac
    case "$1" in
        --source-dir)     SOURCE_DIR="$2";    shift 2 ;;
        --manifest)       MANIFEST="$2";      shift 2 ;;
        --app-id)         APP_ID="$2";        shift 2 ;;
        --app-name)       APP_NAME="$2";      shift 2 ;;
        --version)        VERSION="$2";       shift 2 ;;
        --gpg-key)        GPG_KEY="$2";       shift 2 ;;
        --prebuilt-repo)  PREBUILT_REPO="$2"; shift 2 ;;
        --branch)         BRANCH="$2";        shift 2 ;;
        --dev)            DEV=1;              shift   ;;
        --push)           PUSH=1;             shift   ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -n "$SOURCE_DIR" ] || die "--source-dir is required"
[ -n "$APP_ID" ]     || die "--app-id is required"
[ -n "$APP_NAME" ]   || die "--app-name is required"
[ -n "$VERSION" ]    || die "--version is required (no leading v)"
[ -n "$GPG_KEY" ]    || die "--gpg-key is required (see README for one-time setup)"

# The OSTree repo this publish goes into, as a folder of gh-pages, and the
# remote that users add for it.
if [ "$DEV" = 1 ]; then
    REPO_FOLDER="dev"
    REMOTE_NAME="$HWNHUB_DEV_REMOTE_NAME"
    REMOTE_URL="$HWNHUB_DEV_REMOTE_URL"
    REMOTE_COMMENT="Dev builds of hawwwran's apps, for their owner"
else
    REPO_FOLDER="."
    REMOTE_NAME="hwnhub"
    REMOTE_URL="$HWNHUB_REMOTE_URL"
    REMOTE_COMMENT="Self-hosted Flatpak channel for hawwwran's apps"
fi

if [ -z "$PREBUILT_REPO" ]; then
    [ -n "$MANIFEST" ] || die "--manifest is required unless --prebuilt-repo is given"
    [ -f "$SOURCE_DIR/$MANIFEST" ] || die "manifest not found: $SOURCE_DIR/$MANIFEST"
fi

[ -d "$SOURCE_DIR" ] || die "source dir not found: $SOURCE_DIR"
[ -f "$HWNHUB_REPO_DIR/templates/index.html.tmpl" ] \
    || die "must be run from a hwnhub clone (templates/ missing)"
[ -f "$HWNHUB_REPO_DIR/assets/hwnhub-icon-128x128.png" ] \
    || die "channel icon missing: assets/hwnhub-icon-128x128.png"

# ----- tooling preflight -----------------------------------------------------

for cmd in git gpg ostree flatpak python3; do
    command -v "$cmd" >/dev/null 2>&1 \
        || die "required command not on PATH: $cmd"
done

if [ -z "$PREBUILT_REPO" ]; then
    if ! flatpak --user info org.flatpak.Builder >/dev/null 2>&1; then
        die "org.flatpak.Builder not installed (--user). Install with: flatpak install --user -y flathub org.flatpak.Builder"
    fi
fi

if ! gpg --list-secret-keys "$GPG_KEY" >/dev/null 2>&1; then
    die "no secret GPG key matching '$GPG_KEY' (see README for one-time setup)"
fi

# Resolve to the full long key ID — flatpak-builder accepts short IDs but we
# want the canonical form in apps.json for auditability.
GPG_KEY_LONG=$(gpg --list-secret-keys --keyid-format LONG --with-colons "$GPG_KEY" \
    | awk -F: '/^sec/ {print $5; exit}')
[ -n "$GPG_KEY_LONG" ] || die "couldn't resolve long key ID for $GPG_KEY"

# ----- temp workspace --------------------------------------------------------

# Anchor under $HOME so org.flatpak.Builder (a sandboxed Flatpak) can see it
# via its default --filesystem permissions; /tmp is the sandbox's private /tmp.
WORK=$(mktemp -d -p "$HOME" .hwnhub-publish-XXXXXXXX)

cleanup() {
    channel_close_worktree
    rm -rf "$WORK"
}
trap cleanup EXIT

# ----- gh-pages worktree -----------------------------------------------------

# Before the build: a channel branch that cannot be used should stop the
# publish in a second, not after a build of several minutes.
channel_open_worktree "$WORK/gh-pages"

# ----- build (or accept prebuilt) -------------------------------------------

BUILD_REPO="$WORK/build-repo"

if [ -n "$PREBUILT_REPO" ]; then
    info "Using prebuilt OSTree repo: $PREBUILT_REPO"
    [ -d "$PREBUILT_REPO/objects" ] || die "prebuilt repo missing objects/: $PREBUILT_REPO"
    BUILD_REPO="$PREBUILT_REPO"

    # Verify the ref we need is actually in there, regardless of branch label.
    if ! ostree --repo="$BUILD_REPO" refs | grep -qE "(^|/)${APP_ID}(/|$)"; then
        die "prebuilt repo doesn't carry a ref for $APP_ID"
    fi
    ok "ref present"
else
    info "Building Flatpak from $MANIFEST..."
    if ! flatpak run --user org.flatpak.Builder \
        --force-clean \
        --install-deps-from=flathub \
        --repo="$BUILD_REPO" \
        --gpg-sign="$GPG_KEY_LONG" \
        --default-branch="$BRANCH" \
        "$WORK/build-dir" \
        "$SOURCE_DIR/$MANIFEST"; then
        die "flatpak-builder failed (see ${WORK}/build-dir/*/build/meson-logs/)"
    fi
    ok "built into $BUILD_REPO"
fi

# ----- merge build objects into gh-pages -----------------------------------

# lib/channel.sh's apps.json and landing page are the repo folder's own:
# hwnhub's at the root, hwnhub-dev's in dev/. The channel icons stay at the root.
mkdir -p "$WORKTREE/$REPO_FOLDER" || die "cannot make $REPO_FOLDER/ on gh-pages"
cd "$WORKTREE/$REPO_FOLDER"

if [ ! -d objects ]; then
    info "Initialising archive-z2 OSTree repo in $REPO_FOLDER/ on gh-pages..."
    ostree init --repo=. --mode=archive-z2
    ok "repo initialised"
fi

# Git doesn't track empty directories, so refs/remotes/ and refs/mirrors/
# disappear from gh-pages between publishes. `build-update-repo
# --generate-static-deltas` then fails with "opendir(refs/remotes): No such
# file or directory" when it tries to enumerate every ref kind. Recreate them
# unconditionally — cheap, idempotent, fixes the failure for good.
mkdir -p refs/heads refs/remotes refs/mirrors

info "Importing build into channel repo..."
# Use build-commit-from rather than `ostree pull-local`: pull-local rejects a
# signed source with "Must specify remote name to enable gpg verification" when
# the destination has no matching remote (which is always, for local-to-local).
# build-commit-from copies the ref's content into a fresh commit on the dest
# and signs it with our key in one step — exactly what we want.
# Debug symbols (runtime/<id>.Debug/...) are left out: flatpak-builder makes
# them for every build, nobody installs them from the channel, and they can be
# as large as the app itself.
ALL_REFS=$(ostree --repo="$BUILD_REPO" refs) || die "cannot list the refs of $BUILD_REPO"
[ -n "$ALL_REFS" ] || die "build repo has no refs"
mapfile -t BUILD_REFS < <(grep -v -E '^runtime/[^/]+\.Debug/' <<<"$ALL_REFS")
[ "${#BUILD_REFS[@]}" -gt 0 ] || die "build repo has no refs other than debug symbols"

for ref in "${BUILD_REFS[@]}"; do
    if ! flatpak build-commit-from \
        --src-repo="$BUILD_REPO" \
        --src-ref="$ref" \
        --gpg-sign="$GPG_KEY_LONG" \
        --no-update-summary \
        . "$ref" >/dev/null; then
        die "build-commit-from failed for ref: $ref"
    fi
done
ok "imported ${#BUILD_REFS[@]} ref(s)"

# Debug refs published before they were left out go too, whichever app they
# belong to (after the first publish there are none left); --prune below then
# drops their objects.
CHANNEL_REFS=$(ostree --repo=. refs) || die "cannot list the channel's refs"
for ref in $(grep -E '^runtime/[^/]+\.Debug/' <<<"$CHANNEL_REFS"); do
    ostree --repo=. refs --delete "$ref" || die "failed to remove $ref from the channel"
    ok "removed $ref"
done

# ----- regenerate channel metadata -----------------------------------------

# pubkey.gpg — exported public key, also embedded into the .flatpakref/.flatpakrepo
# files below. Always re-export so a rotated key gets picked up automatically.
gpg --export "$GPG_KEY_LONG" > pubkey.gpg
GPG_KEY_B64=$(base64 -w0 pubkey.gpg)

channel_register_app flatpak "$APP_ID" "$APP_NAME" "$VERSION" \
    "branch=$BRANCH" "flatpakref=$APP_ID.flatpakref"

# Per-app .flatpakref — clicking this in a browser installs the app + adds
# the channel's remote on first install. GPGKey is inline base64 so the user
# doesn't have to trust the URL alone.
#
# It also carries the app's summary, description, homepage and icon, taken
# from the AppStream data flatpak-builder composed into the build. GNOME
# Software shows a .flatpakref's app from the user's local copy of the channel
# catalog, which Flatpak refreshes about once a day; until then an app that is
# new to the channel would get a bare page without these keys.
APP_REF=""
for ref in "${BUILD_REFS[@]}"; do
    case "$ref" in app/"$APP_ID"/*) APP_REF="$ref"; break ;; esac
done
APP_ICON_URL=""
APPSTREAM_GZ="$WORK/appstream.xml.gz"
: > "$APPSTREAM_GZ"
if [ -n "$APP_REF" ]; then
    ostree --repo="$BUILD_REPO" cat "$APP_REF" "/files/share/app-info/xmls/${APP_ID}.xml.gz" \
        > "$APPSTREAM_GZ" 2>/dev/null || : > "$APPSTREAM_GZ"
    mkdir -p icons
    if ostree --repo="$BUILD_REPO" cat "$APP_REF" "/files/share/app-info/icons/flatpak/128x128/${APP_ID}.png" \
        > "icons/${APP_ID}.png" 2>/dev/null && [ -s "icons/${APP_ID}.png" ]; then
        APP_ICON_URL="${REMOTE_URL}icons/${APP_ID}.png"
    else
        rm -f "icons/${APP_ID}.png"
    fi
fi
[ -s "$APPSTREAM_GZ" ] || warn "no AppStream data in the build: ${APP_ID}.flatpakref gets no description"

python3 - "$HWNHUB_REPO_DIR/templates/app.flatpakref.tmpl" "$APP_ID" "$APP_NAME" \
    "$GPG_KEY_B64" "$APP_ICON_URL" "$APPSTREAM_GZ" "$REMOTE_URL" "$REMOTE_NAME" \
    <<'PYEOF' || die "failed to write ${APP_ID}.flatpakref"
import gzip
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

tmpl, app_id, app_name, gpg_key, icon_url, appstream_gz, remote_url, remote_name = sys.argv[1:9]
text = (Path(tmpl).read_text(encoding="utf-8")
        .replace("@APP_ID@", app_id)
        .replace("@APP_NAME@", app_name)
        .replace("@REMOTE_URL@", remote_url)
        .replace("@REMOTE_NAME@", remote_name)
        .replace("@GPG_KEY_BASE64@", gpg_key))

LANG = "{http://www.w3.org/XML/1998/namespace}lang"


def untranslated(parent, tag=None):
    """Child elements (named `tag`) without an xml:lang, in document order."""
    children = parent.findall(tag) if tag else list(parent)
    return [e for e in children if LANG not in e.attrib]


def flat(element):
    return " ".join("".join(element.itertext()).split())


def keyfile_value(value):
    """A GKeyFile string: backslashes and line breaks escaped."""
    return value.replace("\\", "\\\\").replace("\n", "\\n")


extra = {}
raw = Path(appstream_gz).read_bytes()
try:
    root = ET.fromstring(gzip.decompress(raw)) if raw else None
except (ET.ParseError, OSError, EOFError) as e:
    print(f"warning: unreadable AppStream data, no description in the .flatpakref: {e}", file=sys.stderr)
    root = None
if root is not None:
    components = [root] if root.tag == "component" else root.findall("component")
    component = next((c for c in components if c.findtext("id") == app_id), None)
    if component is not None:
        summary = untranslated(component, "summary")
        if summary:
            extra["Comment"] = flat(summary[0])
        description = untranslated(component, "description")
        if description:
            lines = []
            for block in untranslated(description[0]):
                if block.tag == "p":
                    lines.append(flat(block))
                elif block.tag in ("ul", "ol"):
                    lines.extend("• " + flat(li) for li in untranslated(block, "li"))
            extra["Description"] = "\n".join(line for line in lines if line)
        homepage = next((u.text.strip() for u in component.findall("url")
                         if u.get("type") == "homepage" and u.text), None)
        if homepage:
            extra["Homepage"] = homepage
if icon_url:
    extra["Icon"] = icon_url

if not text.endswith("\n"):
    text += "\n"
text += "".join(f"{key}={keyfile_value(value)}\n" for key, value in extra.items())
Path(f"{app_id}.flatpakref").write_text(text, encoding="utf-8")
PYEOF

[ "$DEV" = 1 ] || channel_copy_icons

# Channel-wide .flatpakrepo — lets users add the remote without installing
# any specific app. Rewritten on every publish, so a rotated key or changed
# channel metadata is picked up automatically.
cat > "${REMOTE_NAME}.flatpakrepo" <<EOF
[Flatpak Repo]
Title=${REMOTE_NAME}
Url=${REMOTE_URL}
Homepage=${HWNHUB_HOMEPAGE}
Comment=${REMOTE_COMMENT}
Icon=${HWNHUB_ICON_URL}
GPGKey=${GPG_KEY_B64}
EOF

if [ "$DEV" = 1 ]; then
    channel_render_index dev
else
    channel_render_index
fi

# ----- final summary + signing ---------------------------------------------

info "Regenerating AppStream summary and static deltas..."
# --prune removes what no ref reaches any more; --prune-depth=2 keeps each
# app's current build and the two before it, which is what an update's static
# delta and a downgrade (flatpak update --commit, Flatpal) can go back to.
# Without --prune the depth does nothing, and every build stayed for good.
# The title/comment/homepage/icon go into the signed summary as xa.* keys, and
# clients copy them into their local remote config on every metadata refresh.
# Without them a remote keeps whatever title it was created with: the bundle
# file name for a .flatpak install, the app name for a .flatpakref install.
if ! flatpak build-update-repo \
    --gpg-sign="$GPG_KEY_LONG" \
    --title="$REMOTE_NAME" \
    --comment="$REMOTE_COMMENT" \
    --homepage="$HWNHUB_HOMEPAGE" \
    --icon="$HWNHUB_ICON_URL" \
    --generate-static-deltas \
    --prune \
    --prune-depth=2 \
    .; then
    die "flatpak build-update-repo failed"
fi
ok "summary signed and updated"

# ----- commit + (maybe) push ----------------------------------------------

if [ "$DEV" = 1 ]; then
    channel_commit "Publish ${APP_ID} ${VERSION} into ${REMOTE_NAME}"
else
    channel_commit "Publish ${APP_ID} ${VERSION}"
fi

echo ""
info "Channel state after this publish:"
echo -e "  Landing page : ${CYAN}${REMOTE_URL}${NC}"
echo -e "  Remote       : ${CYAN}${REMOTE_URL}${REMOTE_NAME}.flatpakrepo${NC}"
echo -e "  Install URL  : ${CYAN}${REMOTE_URL}${APP_ID}.flatpakref${NC}"
echo -e "  Branch       : ${CYAN}${BRANCH}${NC}"
echo -e "  Signed by    : ${CYAN}${GPG_KEY_LONG}${NC}"
echo ""

channel_push "$PUSH"
