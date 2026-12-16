#!/usr/bin/env bash
# Re-render the hwnhub channel's landing page without publishing anything.
#
# Every publish script renders the page as its last step, so a change to
# templates/ or lib/page.py reaches the channel only with the next release of
# some app. This script brings it there now: it renders index.html from the
# apps.json on gh-pages, and hwnhub-dev's dev/index.html from dev/apps.json,
# copies the channel icons, and commits.
#
# Usage:
#   render-page.sh [--push]
#
# By default the script stops before pushing. Pass --push to publish for real.

set -u

HWNHUB_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/channel.sh
. "$HWNHUB_REPO_DIR/lib/channel.sh" || { echo "error: lib/channel.sh missing: run from a hwnhub clone" >&2; exit 1; }

PUSH=0

while [ $# -gt 0 ]; do
    case "$1" in
        --push) PUSH=1; shift ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -f "$HWNHUB_REPO_DIR/templates/index.html.tmpl" ] \
    || die "must be run from a hwnhub clone (templates/ missing)"

for cmd in git python3; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not on PATH: $cmd"
done

WORK=$(mktemp -d)

cleanup() {
    channel_close_worktree
    rm -rf "$WORK"
}
trap cleanup EXIT

channel_open_worktree "$WORK/gh-pages"
cd "$WORKTREE" || die "cannot enter $WORKTREE"

# The page lists what apps.json names; a channel without one has no page yet,
# and its first publish makes both.
[ -f apps.json ] || die "nothing is published yet: the first publish renders the page"

channel_copy_icons
channel_render_index

# hwnhub-dev's page, once a dev build was published there.
if [ -f dev/apps.json ]; then
    cd dev || die "cannot enter dev/"
    channel_render_index dev
    cd "$WORKTREE" || die "cannot enter $WORKTREE"
fi

channel_commit "Render the landing page"

echo ""
info "Channel state after this render:"
echo -e "  Landing page : ${CYAN}${HWNHUB_REMOTE_URL}${NC}"
[ -f "$WORKTREE/dev/index.html" ] \
    && echo -e "  Dev page     : ${CYAN}${HWNHUB_DEV_REMOTE_URL}${NC}"
echo ""

channel_push "$PUSH"
