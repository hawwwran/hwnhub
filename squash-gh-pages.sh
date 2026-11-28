#!/usr/bin/env bash
# Replace the history of the gh-pages branch with one commit holding its
# current files.
#
# Every publish commits the channel's files to gh-pages, and a file a later
# publish replaces (an old APK, an old Flatpak build) stays in the history.
# Release scripts clone that history on every release, so it is cut back now
# and then by hand: what the channel serves does not change, only the commits
# behind it go.
#
# Usage:
#   squash-gh-pages.sh            show what would be dropped, change nothing
#   squash-gh-pages.sh --push     make the commit and force-push it
#
# The push is a force-push with a lease on the commit read at the start, so a
# release that pushed gh-pages in between makes it fail instead of being lost.
# Clones with a local gh-pages branch from before the squash cannot publish
# from it any more (publish.sh and publish-apk.sh say so); this clone's own
# branch is moved to the new commit.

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

GIT=(git -C "$HWNHUB_REPO_DIR")

# Read before the fetch, which moves it.
SEEN_BEFORE=$("${GIT[@]}" rev-parse --verify --quiet refs/remotes/origin/gh-pages) || SEEN_BEFORE=""

info "Fetching gh-pages from origin..."
"${GIT[@]}" fetch --quiet origin refs/heads/gh-pages || die "failed to fetch gh-pages from origin"
TIP=$("${GIT[@]}" rev-parse --verify --quiet FETCH_HEAD) || die "failed to read the fetched gh-pages"

COMMITS=$("${GIT[@]}" rev-list --count "$TIP") || die "failed to count the commits of gh-pages"
if [ "$COMMITS" -le 1 ]; then
    ok "gh-pages is one commit already; nothing to do"
    exit 0
fi

# A local branch with publishes that never reached origin would lose them when
# it is moved to the squashed commit below. One from before an earlier squash
# has only commits origin had, and is moved along.
if "${GIT[@]}" show-ref --verify --quiet refs/heads/gh-pages; then
    LOCAL_ONLY=$(channel_unpushed_count "$TIP" "$SEEN_BEFORE") || exit 1
    [ "$LOCAL_ONLY" = 0 ] \
        || die "the local gh-pages has $LOCAL_ONLY commit(s) origin never had: push or drop them first"
fi

TREE=$("${GIT[@]}" rev-parse "$TIP^{tree}")
HISTORY=$("${GIT[@]}" rev-list --objects --disk-usage=human "$TIP") || die "failed to measure gh-pages"
CURRENT=$("${GIT[@]}" rev-list --objects --disk-usage=human --no-walk "$TREE") || die "failed to measure gh-pages"

echo ""
info "gh-pages on origin:"
echo -e "  Commit        : ${CYAN}$("${GIT[@]}" log -1 --format='%h %s' "$TIP")${NC}"
echo -e "  Commits       : ${CYAN}${COMMITS}${NC}"
echo -e "  With history  : ${CYAN}${HISTORY}${NC}"
echo -e "  Current files : ${CYAN}${CURRENT}${NC}"
echo ""

if [ "$PUSH" != 1 ]; then
    warn "nothing changed (re-run with --push to replace the history with one commit)"
    exit 0
fi

SQUASHED=$("${GIT[@]}" -c user.name="hwnhub" -c user.email="hwnhub@hawwwran.dev" commit-tree "$TREE" \
    -m "Channel as of $("${GIT[@]}" log -1 --format=%h "$TIP"), history squashed") \
    || die "failed to make the squashed commit"
[ "$("${GIT[@]}" rev-parse "$SQUASHED^{tree}")" = "$TREE" ] || die "the squashed commit does not hold the same files"

info "Force-pushing the squashed gh-pages..."
"${GIT[@]}" push --quiet --force-with-lease="refs/heads/gh-pages:$TIP" origin "$SQUASHED:refs/heads/gh-pages" \
    || die "the push was refused (did a release push gh-pages meanwhile?); nothing changed"
ok "gh-pages is now $("${GIT[@]}" rev-parse --short "$SQUASHED"), one commit"

# A worktree left registered by a killed publish would keep the branch checked out.
"${GIT[@]}" worktree prune
if "${GIT[@]}" branch --quiet --force gh-pages "$SQUASHED"; then
    ok "local gh-pages moved to it"
else
    warn "the local gh-pages could not be moved; delete it: git branch -D gh-pages"
fi
