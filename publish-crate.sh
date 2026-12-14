#!/usr/bin/env bash
# Publish a Rust crate into the hwnhub channel's Cargo registry.
#
# Takes a .crate that `cargo package` made, adds it to the registry under
# cargo/ on gh-pages (the file and its line in the index), re-renders the
# landing page and commits. There is no `cargo publish` here: the registry is
# plain files, and this script is what writes them.
#
# Usage:
#   publish-crate.sh \
#     --crate    /path/to/target/package/tasket-probe-0.1.0.crate \
#     --version  0.1.0 \
#     [--push]
#
# A published version is never replaced or removed: a Cargo.lock names the
# file by its checksum. A crate that depends on another crate of this registry
# is published after it.
#
# By default the script stops before pushing. Pass --push to publish for real.

set -u

HWNHUB_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/channel.sh
. "$HWNHUB_REPO_DIR/lib/channel.sh" || { echo "error: lib/channel.sh missing: run from a hwnhub clone" >&2; exit 1; }

# GitHub refuses a file over 100 MB in a push.
MAX_CRATE_BYTES=$((95 * 1024 * 1024))

CRATE=""
VERSION=""
PUSH=0

while [ $# -gt 0 ]; do
    case "$1" in
        --crate|--version)
            [ $# -ge 2 ] || die "$1 needs a value" ;;
    esac
    case "$1" in
        --crate)    CRATE="$2";   shift 2 ;;
        --version)  VERSION="$2"; shift 2 ;;
        --push)     PUSH=1;       shift   ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -n "$CRATE" ]   || die "--crate is required"
[ -n "$VERSION" ] || die "--version is required (no leading v)"

[ -f "$CRATE" ] || die "crate not found: $CRATE"
[ -f "$HWNHUB_REPO_DIR/templates/index.html.tmpl" ] \
    || die "must be run from a hwnhub clone (templates/ missing)"

for cmd in git python3 cargo; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not on PATH: $cmd"
done

# Absolute: the script changes into the gh-pages worktree further down.
CRATE="$(cd "$(dirname "$CRATE")" && pwd)/$(basename "$CRATE")"

info "Checking the crate..."
FACTS=$(python3 -I "$HWNHUB_REPO_DIR/lib/crate.py" inspect "$CRATE") || die "the crate does not pass (see above)"
fact() { python3 -I -c 'import json, sys; print(json.loads(sys.argv[1])[sys.argv[2]])' "$1" "$2"; }
NAME=$(fact "$FACTS" name)
CRATE_VERSION=$(fact "$FACTS" version)
[ "$CRATE_VERSION" = "$VERSION" ] || die "the crate says version $CRATE_VERSION, not $VERSION"
[ "$(stat -c %s "$CRATE")" -le "$MAX_CRATE_BYTES" ] \
    || die "the crate is over $((MAX_CRATE_BYTES / 1024 / 1024)) MB, more than GitHub takes in one file"
ok "$NAME $VERSION"

WORK=$(mktemp -d)

cleanup() {
    channel_close_worktree
    rm -rf "$WORK"
}
trap cleanup EXIT

channel_open_worktree "$WORK/gh-pages"
cd "$WORKTREE" || die "cannot enter $WORKTREE"

info "Adding it to the registry..."
ADDED=$(python3 -I "$HWNHUB_REPO_DIR/lib/crate.py" add "$CRATE" \
    --index "$HWNHUB_CARGO_INDEX" --dl-base "${HWNHUB_REMOTE_URL}cargo/") \
    || die "the registry does not take this crate (see above)"
if [ "$(fact "$ADDED" added)" != "True" ]; then
    warn "$NAME $VERSION is published with these contents already: nothing to do"
    exit 0
fi
NEWEST=$(fact "$ADDED" newest)
ok "$(fact "$ADDED" index) lists $NAME $VERSION"

# The page shows a crate's newest version, which an older line's patch
# release is not.
channel_register_app crate "$NAME" "$NAME" "$NEWEST" \
    "description=$(fact "$ADDED" description)" "crate=$(fact "$ADDED" crate)"

channel_copy_icons
channel_render_index

channel_commit "Publish crate ${NAME} ${VERSION}"

echo ""
info "Channel state after this publish:"
echo -e "  Landing page : ${CYAN}${HWNHUB_REMOTE_URL}#rust${NC}"
echo -e "  Registry     : ${CYAN}${HWNHUB_CARGO_INDEX}${NC}"
echo -e "  Crate        : ${CYAN}${HWNHUB_REMOTE_URL}cargo/crates/${NAME}/${NAME}-${VERSION}.crate${NC}"
echo ""

channel_push "$PUSH"
