#!/usr/bin/env bash
# Publish a signed APK into the hwnhub channel's F-Droid repo.
#
# The Android counterpart of publish.sh. Takes an APK that is already built and
# signed with the app's own key, makes it the only version of that app in the
# F-Droid repo on gh-pages (fdroid/repo), has `fdroid update` regenerate and
# sign the repo index, re-renders the landing page and commits.
#
# Usage:
#   publish-apk.sh \
#     --apk           /path/to/app-release.apk \
#     --app-id        com.hawwwran.strumbook \
#     --app-name      "StrumBook" \
#     --version       0.2.0 \
#     --cert-sha256   <SHA-256 of the app's signing certificate> \
#     --metadata-dir  /path/to/app/fastlane/metadata/android \
#     [--changelog-file notes.md] \
#     [--category Multimedia] \
#     [--license GPL-3.0-or-later] \
#     [--fdroid-key-dir ~/.config/hwnhub/fdroid] \
#     [--push]
#
# --metadata-dir holds one folder per locale (en-US is required) with
# summary.txt, description.txt and optionally title.txt, images/ and
# changelogs/<versionCode>.txt, the layout F-Droid and fastlane share. It is
# copied to the public gh-pages branch as it is.
#
# The repo's signing key never enters the gh-pages worktree: the keystore and
# its password stay in --fdroid-key-dir (see README for the one-time setup).
#
# By default the script stops before pushing. Pass --push to publish for real.

set -u

HWNHUB_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/channel.sh
. "$HWNHUB_REPO_DIR/lib/channel.sh" || { echo "error: lib/channel.sh missing: run from a hwnhub clone" >&2; exit 1; }

FDROID_REPO_NAME="hwnhub"
FDROID_REPO_DESCRIPTION="Android apps by hawwwran, published from their release scripts."
FDROID_KEY_ALIAS="hwnhub"
# GitHub refuses a file over 100 MB in a push.
MAX_APK_BYTES=$((95 * 1024 * 1024))

APK=""
APP_ID=""
APP_NAME=""
VERSION=""
CERT_SHA256=""
METADATA_DIR=""
CHANGELOG_FILE=""
CATEGORY=""
LICENSE=""
KEY_DIR="$HOME/.config/hwnhub/fdroid"
PUSH=0

while [ $# -gt 0 ]; do
    case "$1" in
        --apk|--app-id|--app-name|--version|--cert-sha256|--metadata-dir|--changelog-file|\
        --category|--license|--fdroid-key-dir)
            [ $# -ge 2 ] || die "$1 needs a value" ;;
    esac
    case "$1" in
        --apk)             APK="$2";            shift 2 ;;
        --app-id)          APP_ID="$2";         shift 2 ;;
        --app-name)        APP_NAME="$2";       shift 2 ;;
        --version)         VERSION="$2";        shift 2 ;;
        --cert-sha256)     CERT_SHA256="$2";    shift 2 ;;
        --metadata-dir)    METADATA_DIR="$2";   shift 2 ;;
        --changelog-file)  CHANGELOG_FILE="$2"; shift 2 ;;
        --category)        CATEGORY="$2";       shift 2 ;;
        --license)         LICENSE="$2";        shift 2 ;;
        --fdroid-key-dir)  KEY_DIR="$2";        shift 2 ;;
        --push)            PUSH=1;              shift   ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -n "$APK" ]          || die "--apk is required"
[ -n "$APP_ID" ]       || die "--app-id is required"
[ -n "$APP_NAME" ]     || die "--app-name is required"
[ -n "$VERSION" ]      || die "--version is required (no leading v)"
[ -n "$CERT_SHA256" ]  || die "--cert-sha256 is required (apksigner verify --print-certs <apk>)"
[ -n "$METADATA_DIR" ] || die "--metadata-dir is required"

[ -f "$APK" ] || die "APK not found: $APK"
# The app id becomes part of file names on gh-pages.
[[ "$APP_ID" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$ ]] \
    || die "not an Android application id: $APP_ID"
[ -f "$METADATA_DIR/en-US/summary.txt" ] || [ -f "$METADATA_DIR/en-US/short_description.txt" ] \
    || die "no en-US/summary.txt in $METADATA_DIR"
[ -z "$CHANGELOG_FILE" ] || [ -f "$CHANGELOG_FILE" ] || die "changelog file not found: $CHANGELOG_FILE"
[ -f "$HWNHUB_REPO_DIR/templates/index.html.tmpl" ] \
    || die "must be run from a hwnhub clone (templates/ missing)"

# Absolute: the script changes into the gh-pages worktree further down.
APK="$(cd "$(dirname "$APK")" && pwd)/$(basename "$APK")"
METADATA_DIR="$(cd "$METADATA_DIR" && pwd)"
[ -z "$CHANGELOG_FILE" ] \
    || CHANGELOG_FILE="$(cd "$(dirname "$CHANGELOG_FILE")" && pwd)/$(basename "$CHANGELOG_FILE")"
[ ! -d "$KEY_DIR" ] || KEY_DIR="$(cd "$KEY_DIR" && pwd)"
CERT_SHA256=$(echo "$CERT_SHA256" | tr -d ':' | tr 'A-F' 'a-f')

# fdroid cuts a text that is over its limit without a word, mid-sentence.
python3 - "$METADATA_DIR" <<'PYEOF' || die "a metadata text is over F-Droid's limit"
import sys
from pathlib import Path

metadata_dir = Path(sys.argv[1])
LIMITS = {
    "title.txt": 50, "name.txt": 50,
    "summary.txt": 80, "short_description.txt": 80,
    "description.txt": 4000, "full_description.txt": 4000,
}


def length(path):
    return len(path.read_text(encoding="utf-8").rstrip())


over = False
for path in sorted(metadata_dir.glob("*/*.txt")):
    limit = LIMITS.get(path.name)
    if limit and length(path) > limit:
        print(f"  {path.relative_to(metadata_dir)}: {length(path)} characters, the limit is {limit}",
              file=sys.stderr)
        over = True
sys.exit(1 if over else 0)
PYEOF

# aapt2 and apksigner from the newest Android SDK build-tools, else from PATH:
# a distribution's packaged copies can be too old to read a current APK.
sdk_tool() {
    local dir found
    for dir in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/Android/Sdk"; do
        [ -n "$dir" ] && [ -d "$dir/build-tools" ] || continue
        found=$(find "$dir/build-tools" -maxdepth 2 -name "$1" | sort -V | tail -n 1)
        if [ -n "$found" ]; then
            echo "$found"
            return
        fi
    done
    command -v "$1"
}

for cmd in git python3 fdroid keytool; do
    command -v "$cmd" >/dev/null 2>&1 \
        || die "required command not on PATH: $cmd"
done
AAPT2=$(sdk_tool aapt2)         || die "aapt2 not found: set ANDROID_HOME to an Android SDK with build-tools"
APKSIGNER=$(sdk_tool apksigner) || die "apksigner not found: set ANDROID_HOME to an Android SDK with build-tools"

[ -f "$KEY_DIR/keystore.p12" ] && [ -f "$KEY_DIR/keystore-pass" ] \
    || die "no keystore.p12 and keystore-pass in $KEY_DIR (see README for one-time setup)"

# Runs "$@" with the keystore password in its environment only, so it does not
# sit in this script's environment for every other child process to inherit.
with_keystore_pass() {
    HWNHUB_FDROID_KEYSTOREPASS="$(cat "$KEY_DIR/keystore-pass")" "$@"
}

KEY_FINGERPRINT=$(with_keystore_pass keytool -J-Duser.language=en -list \
    -keystore "$KEY_DIR/keystore.p12" -alias "$FDROID_KEY_ALIAS" \
    -storepass:env HWNHUB_FDROID_KEYSTOREPASS 2>/dev/null \
    | sed -n 's/.*(SHA-256): //p' | tr -d ':')
[ -n "$KEY_FINGERPRINT" ] || die "cannot open $KEY_DIR/keystore.p12 with keystore-pass"
# Phones that added the repo trust exactly this key: an index signed with
# another one is refused by every one of them.
[ "$KEY_FINGERPRINT" = "$HWNHUB_FDROID_FINGERPRINT" ] \
    || die "the key in $KEY_DIR is not the channel's key ($HWNHUB_FDROID_FINGERPRINT)"

info "Checking the APK..."
BADGING=$("$AAPT2" dump badging "$APK" 2>/dev/null) || die "aapt2 cannot read $APK"
# The space keeps "name" from matching compileSdkVersionCodename.
apk_field() { sed -n "1s/.* $1='\([^']*\)'.*/\1/p" <<<"$BADGING"; }
APK_ID=$(apk_field name)
APK_VERSION=$(apk_field versionName)
VERSION_CODE=$(apk_field versionCode)
APK_SIGNERS=$("$APKSIGNER" verify --print-certs "$APK" 2>/dev/null) \
    || die "apksigner does not accept the APK's signature"
# One line per signer; an APK with a rotated key lists the older ones too.
APK_CERTS=$(sed -n 's/^Signer .*certificate SHA-256 digest: //p' <<<"$APK_SIGNERS")

[ "$APK_ID" = "$APP_ID" ]       || die "the APK is ${APK_ID:-unreadable}, not $APP_ID"
[ "$APK_VERSION" = "$VERSION" ] || die "the APK says version $APK_VERSION, not $VERSION"
[[ "$VERSION_CODE" =~ ^[0-9]+$ ]] || die "the APK has no versionCode"
# Android only takes an update signed with the key of the installed app.
grep -qxF "$CERT_SHA256" <<<"$APK_CERTS" \
    || die "the APK is not signed with the app's release key; it is signed with: ${APK_CERTS:-nothing apksigner lists}"
if grep -q '^application-debuggable' <<<"$BADGING"; then
    die "the APK is a debug build"
fi
[ "$(stat -c %s "$APK")" -le "$MAX_APK_BYTES" ] \
    || die "the APK is over $((MAX_APK_BYTES / 1024 / 1024)) MB, more than GitHub takes in one file"
ok "$APP_ID $VERSION (build $VERSION_CODE), signed with the release key"

WORK=$(mktemp -d)

cleanup() {
    channel_close_worktree
    rm -rf "$WORK"
}
trap cleanup EXIT

channel_open_worktree "$WORK/gh-pages"
cd "$WORKTREE" || die "cannot enter $WORKTREE"

PUBLISHED=$(python3 - "$APP_ID" <<'PYEOF'
import json
import sys
from pathlib import Path

path = Path("apps.json")
apps = json.loads(path.read_text() or "[]") if path.exists() else []
print(next((f'{a["version_code"]} {a["version"]}' for a in apps
            if a["app_id"] == sys.argv[1] and a.get("kind") == "apk"), ""))
PYEOF
) || die "cannot read apps.json"
read -r PUBLISHED_CODE PUBLISHED_VERSION <<<"$PUBLISHED"
# Android compares versionCode, not the name: a phone never goes back to a
# lower one, and takes an equal one for what it already has.
if [ -n "$PUBLISHED_CODE" ]; then
    [ "$VERSION_CODE" -ge "$PUBLISHED_CODE" ] \
        || die "build $VERSION_CODE is older than the published build $PUBLISHED_CODE"
    if [ "$VERSION_CODE" -eq "$PUBLISHED_CODE" ] && [ "$VERSION" != "$PUBLISHED_VERSION" ]; then
        die "build $VERSION_CODE is published as $PUBLISHED_VERSION: $VERSION needs a higher versionCode"
    fi
fi

info "Placing the APK into the F-Droid repo..."
mkdir -p fdroid/repo fdroid/metadata

# Only the latest version of an app is served. The suffix check keeps
# com.example.app from taking com.example.app_extra's files with it.
for old in fdroid/repo/"${APP_ID}"_*.apk; do
    [ -e "$old" ] || continue
    code=${old##*/"${APP_ID}"_}
    code=${code%.apk}
    case "$code" in ''|*[!0-9]*) continue ;; esac
    rm -f "$old"
done
APK_NAME="${APP_ID}_${VERSION_CODE}.apk"
cp "$APK" "fdroid/repo/$APK_NAME" || die "failed to copy the APK"

# fdroid extracts every app's icons again on each run (the work folder below
# starts empty, so it has no cache), which leaves none behind for a removed APK.
# The same goes for the graphics it copies out of this app's metadata.
rm -rf fdroid/repo/icons fdroid/repo/icons-* "fdroid/repo/$APP_ID"
# fdroid serves a store graphic under a name with its hash (icon_<sha256>.png),
# made as a hard link to icon.png, and deletes such a file on the next run when
# it is not a hard link of its base any more, taking it for stale. A checkout
# never has hard links, so every other app's hashed graphic would be deleted
# while the index still names it. They are removed here; fdroid makes them
# again, unchanged, from the base files.
find fdroid/repo -mindepth 3 -maxdepth 3 -type f \
    \( -name 'icon_*' -o -name 'featureGraphic_*' -o -name 'promoGraphic_*' -o -name 'tvBanner_*' \) \
    -delete

rm -rf "fdroid/metadata/$APP_ID"
mkdir -p "fdroid/metadata/$APP_ID"
# -L: a symlinked file arrives as a plain copy, so nothing below can write
# through it into the app's own tree.
cp -RL "$METADATA_DIR"/. "fdroid/metadata/$APP_ID/" || die "failed to copy the metadata"
if [ ! -f "fdroid/metadata/$APP_ID/en-US/title.txt" ] && [ ! -f "fdroid/metadata/$APP_ID/en-US/name.txt" ]; then
    printf '%s\n' "$APP_NAME" > "fdroid/metadata/$APP_ID/en-US/title.txt"
fi
if [ -s "$CHANGELOG_FILE" ]; then
    mkdir -p "fdroid/metadata/$APP_ID/en-US/changelogs"
    cp "$CHANGELOG_FILE" "fdroid/metadata/$APP_ID/en-US/changelogs/$VERSION_CODE.txt"
fi
# This build's release notes come as --changelog-file or with the metadata, as
# changelogs/<versionCode>.txt. They are usually Markdown (they also go to a
# GitHub release), and the F-Droid client shows them as plain text: `code`
# keeps its text as it is, **bold** loses its marks, [text](link) becomes
# "text (link)". Bullets stay. Notes over the limit are published cut rather
# than holding the release back.
python3 - "fdroid/metadata/$APP_ID" "$VERSION_CODE" <<'PYEOF' || die "failed to prepare the release notes"
import re
import sys
from pathlib import Path

LINK = re.compile(r"\[([^\]]+)\]\(((?:[^()\s]|\([^()\s]*\))+)\)")
# Only ** that opens before a word and closes after one: 2**10 stays as it is.
BOLD = re.compile(r"(?<![\w*])\*\*(?=\S)(.+?)(?<=\S)\*\*(?![\w*])")


def plain(text):
    parts = re.split(r"(`[^`\n]*`)", text)
    for i, part in enumerate(parts):
        if i % 2:
            parts[i] = part[1:-1]
        else:
            parts[i] = BOLD.sub(r"\1", LINK.sub(r"\1 (\2)", part))
    return "".join(parts)


metadata_dir, code = Path(sys.argv[1]), sys.argv[2]
for path in sorted(metadata_dir.glob(f"*/changelogs/{code}.txt")):
    text = plain(path.read_text(encoding="utf-8"))
    path.write_text(text, encoding="utf-8")
    if len(text.rstrip()) > 500:
        print(f"  warning: {path.relative_to(metadata_dir)} has {len(text.rstrip())} characters; "
              "F-Droid shows the first 500 as what's new", file=sys.stderr)
PYEOF

# Written as JSON, which YAML reads as it is: no value needs quoting rules
# (a version like 0.10 would otherwise be read as the number 0.1).
# AllowedAPKSigningKeys makes fdroid itself leave out an APK signed with
# another key. The Builds entry is there for the changelog alone: nothing is
# built from it, but fdroid only puts "what's new" into the index for a
# version that has one.
python3 - "$APP_ID" "$CERT_SHA256" "$VERSION" "$VERSION_CODE" "$CATEGORY" "$LICENSE" <<'PYEOF' || die "failed to write the app's metadata"
import json
import sys
from pathlib import Path

app_id, cert, version, code, category, license_id = sys.argv[1:7]
fields = {
    "AllowedAPKSigningKeys": cert,
    "CurrentVersion": version,
    "CurrentVersionCode": int(code),
    "Builds": [{"versionName": version, "versionCode": int(code)}],
}
if category:
    fields["Categories"] = [category]
if license_id:
    fields["License"] = license_id
Path(f"fdroid/metadata/{app_id}.yml").write_text(json.dumps(fields, indent=2) + "\n")
PYEOF

# fdroid reads config.yml from the folder it runs in and writes caches beside
# it. That folder is outside the worktree, with only repo/ and metadata/
# linked into it, so neither the config nor the caches can be committed.
FDROID_WORK="$WORK/fdroid"
mkdir -p "$FDROID_WORK"
ln -s "$WORKTREE/fdroid/repo" "$FDROID_WORK/repo"
ln -s "$WORKTREE/fdroid/metadata" "$FDROID_WORK/metadata"
# The repo icon: fdroid takes icon.png from the folder it runs in.
cp "$HWNHUB_REPO_DIR/assets/hwnhub-icon-192x192.png" "$FDROID_WORK/icon.png" \
    || die "channel icon missing: assets/hwnhub-icon-192x192.png"
# apksigner is named so that fdroid verifies the APKs with the copy that
# checked this one above, not with an older one it finds on PATH first.
(umask 077; python3 - "$HWNHUB_FDROID_URL" "$FDROID_REPO_NAME" "$FDROID_REPO_DESCRIPTION" \
    "$KEY_DIR/keystore.p12" "$FDROID_KEY_ALIAS" "$APKSIGNER" > "$FDROID_WORK/config.yml" <<'PYEOF'
import json
import sys

url, name, description, keystore, alias, apksigner = sys.argv[1:7]
password = {"env": "HWNHUB_FDROID_KEYSTOREPASS"}
print(json.dumps({
    "repo_url": url,
    "repo_name": name,
    "repo_description": description,
    "keystore": keystore,
    "repo_keyalias": alias,
    "keystorepass": password,
    "keypass": password,
    "apksigner": apksigner,
}, indent=2))
PYEOF
) || die "failed to write fdroid's config"

info "Regenerating and signing the F-Droid index..."
(cd "$FDROID_WORK" && with_keystore_pass fdroid update) || die "fdroid update failed"

# fdroid's run report: it names this machine's paths and is of no use to a phone.
rm -rf fdroid/repo/status

channel_register_app apk "$APP_ID" "$APP_NAME" "$VERSION" \
    "version_code=$VERSION_CODE" "apk=fdroid/repo/$APK_NAME"

# fdroid leaves an APK it does not accept out of the index and still exits 0,
# and it scans every app's APK again on each run: the index has to serve this
# build, and each other Android app in apps.json at the build listed there.
# Every file the index names (APKs, icons, graphics) has to be there too.
INDEX_NOTE=$(python3 - "$APP_ID" "$CERT_SHA256" <<'PYEOF'
import json
import sys
from pathlib import Path

app_id, cert = sys.argv[1:3]
index = json.loads(Path("fdroid/repo/index-v2.json").read_text())
packages = index["packages"]
registered = {a["app_id"]: int(a["version_code"])
              for a in json.loads(Path("apps.json").read_text()) if a.get("kind") == "apk"}
served = {name: sorted(v["manifest"]["versionCode"] for v in package["versions"].values())
          for name, package in packages.items()}

wrong = False
for name in sorted(registered.keys() | served.keys()):
    if served.get(name) != [registered.get(name)]:
        print(f"  {name}: apps.json lists build {registered.get(name)}, the index serves {served.get(name)}",
              file=sys.stderr)
        wrong = True


def file_entries(node):
    if isinstance(node, dict):
        if isinstance(node.get("name"), str) and "sha256" in node:
            yield node
        for value in node.values():
            yield from file_entries(value)
    elif isinstance(node, list):
        for value in node:
            yield from file_entries(value)


for entry in file_entries(index):
    path = Path("fdroid/repo") / entry["name"].lstrip("/")
    if not path.is_file() or path.stat().st_size != entry.get("size", path.stat().st_size):
        print(f"  the index names {entry['name']}, which is not in fdroid/repo as listed", file=sys.stderr)
        wrong = True
if wrong:
    sys.exit(1)

signers = [s for v in packages[app_id]["versions"].values() for s in v["manifest"]["signer"]["sha256"]]
if cert not in signers:
    print(f"  {app_id}: the index lists the signers {signers}", file=sys.stderr)
    sys.exit(1)
if "icon" not in packages[app_id]["metadata"]:
    print("no-icon")
PYEOF
) || die "the F-Droid index does not match apps.json or names a missing file (see above); nothing was committed"
ok "index signed, $APK_NAME is the served version"
# fdroid takes the icon out of an APK only when the launcher icon is a PNG. A
# release build's is usually an adaptive (XML) one.
[ "$INDEX_NOTE" != no-icon ] \
    || warn "the app has no icon in the index: add en-US/images/icon.png to the metadata"

if find fdroid \( -name config.yml -o -name '*.p12' -o -name '*.jks' -o -name keystore-pass \) | grep -q .; then
    die "a key or config file is in the worktree's fdroid/ folder; nothing was committed"
fi

channel_copy_icons
channel_render_index

channel_commit "Publish ${APP_ID} ${VERSION}"

echo ""
info "Channel state after this publish:"
echo -e "  Landing page : ${CYAN}${HWNHUB_REMOTE_URL}${NC}"
echo -e "  F-Droid repo : ${CYAN}${HWNHUB_FDROID_URL}${NC}"
echo -e "  APK          : ${CYAN}${HWNHUB_REMOTE_URL}fdroid/repo/${APK_NAME}${NC}"
echo -e "  Signed by    : ${CYAN}${HWNHUB_FDROID_FINGERPRINT}${NC}"
echo ""

channel_push "$PUSH"
