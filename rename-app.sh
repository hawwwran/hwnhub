#!/usr/bin/env bash
# Retire a Flatpak app of the hwnhub channel in favor of the app that replaces
# it under a new app ID.
#
# Each ref of the old app gets a new commit: the same files, marked end-of-life
# with a rebase to the new app ID (flatpak build-commit-from
# --end-of-life-rebase). An installed copy moves to the new app on its next
# update. The old app also leaves apps.json and the landing page, and its
# .flatpakref and icon are deleted. Its refs stay in the repo: installed copies
# learn of the rebase from them.
#
# Usage:
#   rename-app.sh \
#     --from    <old-id> \
#     --to      <new-id> \
#     --gpg-key <KEYID> \
#     [--dev] \
#     [--push]
#
# The new app has to be published in the same repo first, in every arch and
# branch the old one has. A ref already marked is left as it is, so a second run
# changes nothing.
#
# By default the script stops before pushing. Pass --push to publish for real.
# --dev works on hwnhub-dev, in dev/ of the site, instead of hwnhub.

set -u

HWNHUB_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/channel.sh
. "$HWNHUB_REPO_DIR/lib/channel.sh" || { echo "error: lib/channel.sh missing: run from a hwnhub clone" >&2; exit 1; }
# shellcheck source=lib/flatpak.sh
. "$HWNHUB_REPO_DIR/lib/flatpak.sh" || die "lib/flatpak.sh missing: run from a hwnhub clone"

FROM=""
TO=""
GPG_KEY=""
DEV=0
PUSH=0

while [ $# -gt 0 ]; do
    case "$1" in
        --from|--to|--gpg-key)
            [ $# -ge 2 ] || die "$1 needs a value" ;;
    esac
    case "$1" in
        --from)     FROM="$2";    shift 2 ;;
        --to)       TO="$2";      shift 2 ;;
        --gpg-key)  GPG_KEY="$2"; shift 2 ;;
        --dev)      DEV=1;        shift   ;;
        --push)     PUSH=1;       shift   ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -n "$FROM" ]    || die "--from is required"
[ -n "$TO" ]      || die "--to is required"
[ -n "$GPG_KEY" ] || die "--gpg-key is required (see README for one-time setup)"

APP_ID_PATTERN='^[A-Za-z_][A-Za-z0-9_-]*(\.[A-Za-z_][A-Za-z0-9_-]*)+$'
for id in "$FROM" "$TO"; do
    [[ $id =~ $APP_ID_PATTERN ]] || die "not an app ID: $id"
done
[ "$FROM" != "$TO" ] || die "--from and --to are the same app ID"
# The old app's refs are told apart by the prefix "$FROM.", which the new app's
# would then have too.
case "$TO" in
    "$FROM".*) die "--to must not start with --from and a dot" ;;
esac

[ -f "$HWNHUB_REPO_DIR/templates/index.html.tmpl" ] \
    || die "must be run from a hwnhub clone (templates/ missing)"

for cmd in git gpg ostree flatpak python3; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not on PATH: $cmd"
done

if [ "$DEV" = 1 ]; then
    flatpak_select_repo dev
else
    flatpak_select_repo
fi
GPG_KEY_LONG=$(flatpak_long_key "$GPG_KEY") || exit 1

WORK=$(mktemp -d)

cleanup() {
    channel_close_worktree
    rm -rf "$WORK"
}
trap cleanup EXIT

channel_open_worktree "$WORK/gh-pages"
[ -d "$WORKTREE/$REPO_FOLDER/objects" ] || die "$REMOTE_NAME has no Flatpak repo on gh-pages"
cd "$WORKTREE/$REPO_FOLDER" || die "cannot enter $REPO_FOLDER/ on gh-pages"
flatpak_fix_ref_dirs

# ----- the old app's refs ----------------------------------------------------

REFS=$(ostree --repo=. refs) || die "cannot list the refs of $REMOTE_NAME"
APP_IDS=$(awk -F/ '$1 == "app" {print $2}' <<<"$REFS" | sort -u)

# The app an extension belongs to: the longest app ID that its ID starts with,
# followed by a dot. com.x.app.Devel.Locale is com.x.app.Devel's, not
# com.x.app's.
owner_of() {
    local owner="" app
    while IFS= read -r app; do
        case "$1" in
            "$app".*) [ "${#app}" -gt "${#owner}" ] && owner=$app ;;
        esac
    done <<<"$APP_IDS"
    echo "$owner"
}

# The app and its extensions (a Locale, for one) under the old ID, each with
# the ref of the new app that takes its place.
OLD_REFS=()
NEW_REFS=()
while IFS= read -r ref; do
    case "$ref" in
        app/"$FROM"/*) ;;
        runtime/"$FROM".*/*)
            id=${ref#runtime/}
            [ "$(owner_of "${id%%/*}")" = "$FROM" ] || continue
            ;;
        *) continue ;;
    esac
    rest=${ref#*/}
    new="${ref%%/*}/$TO${rest#"$FROM"}"
    grep -qxF "$new" <<<"$REFS" \
        || die "$new is not in $REMOTE_NAME: publish $TO there first"
    OLD_REFS+=("$ref")
    NEW_REFS+=("$new")
done <<<"$REFS"
[ "${#OLD_REFS[@]}" -gt 0 ] || die "$FROM has no refs in $REMOTE_NAME"

rebase_of() {
    ostree --repo=. show --print-metadata-key=ostree.endoflife-rebase "$1" 2>/dev/null
}

TO_MARK=()
for i in "${!OLD_REFS[@]}"; do
    ref=${OLD_REFS[$i]}
    new=${NEW_REFS[$i]}
    # Printed as a GVariant string, in single quotes.
    marked=$(rebase_of "$ref") || marked=""
    if [ "$marked" = "'$new'" ]; then
        ok "$ref already in favor of $new"
    elif [ -n "$marked" ]; then
        die "$ref is already retired in favor of $marked"
    else
        TO_MARK+=("$ref")
    fi
done

if [ "${#TO_MARK[@]}" -gt 0 ]; then
    info "Marking ${#TO_MARK[@]} ref(s) end-of-life in favor of $TO..."
    for ref in "${TO_MARK[@]}"; do
        # Every run would add one more commit, hence the check above.
        flatpak build-commit-from \
            --src-ref="$ref" \
            --end-of-life-rebase="$FROM=$TO" \
            --timestamp=NOW \
            --gpg-sign="$GPG_KEY_LONG" \
            --no-update-summary \
            . "$ref" >/dev/null || die "build-commit-from failed for ref: $ref"
    done
    for i in "${!OLD_REFS[@]}"; do
        [ "$(rebase_of "${OLD_REFS[$i]}")" = "'${NEW_REFS[$i]}'" ] \
            || die "${OLD_REFS[$i]} did not get the rebase to ${NEW_REFS[$i]}"
    done
    ok "marked: ${TO_MARK[*]}"
fi

# ----- the old app's listing -------------------------------------------------

channel_unregister_app flatpak "$FROM" || ok "apps.json has no $FROM"
rm -f "$FROM.flatpakref" || die "cannot delete $FROM.flatpakref"
# A Chrome extension of the same app ID shows this icon too.
if ! channel_lists_app "$FROM"; then
    rm -f "icons/$FROM.png" || die "cannot delete icons/$FROM.png"
fi

if [ "$DEV" = 1 ]; then
    channel_render_index dev
else
    channel_render_index
fi

if [ "${#TO_MARK[@]}" = 0 ] && [ -z "$(git -C "$WORKTREE" status --porcelain)" ]; then
    warn "nothing to change: $FROM is already retired in favor of $TO in $REMOTE_NAME"
    # The retirement may be a commit of a run without --push, which says to
    # run again with it.
    [ "$PUSH" = 1 ] && channel_push 1
    exit 0
fi

flatpak_update_summary "$GPG_KEY_LONG"

# ----- commit + (maybe) push ----------------------------------------------

if [ "$DEV" = 1 ]; then
    channel_commit "Retire ${FROM} in favor of ${TO} in ${REMOTE_NAME}"
else
    channel_commit "Retire ${FROM} in favor of ${TO}"
fi

echo ""
info "Channel state after this rename:"
echo -e "  Landing page : ${CYAN}${REMOTE_URL}${NC}"
echo -e "  Retired      : ${CYAN}${OLD_REFS[*]}${NC}"
echo -e "  In favor of  : ${CYAN}${NEW_REFS[*]}${NC}"
echo -e "  Signed by    : ${CYAN}${GPG_KEY_LONG}${NC}"
echo ""

channel_push "$PUSH"
