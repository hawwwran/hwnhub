# The channel side of a publish: the gh-pages worktree, the app registry
# (apps.json), the landing page, and the commit and push that end a publish.
#
# Sourced by publish.sh (Flatpak), publish-apk.sh (Android), publish-crx.sh
# (Chrome extensions) and publish-crate.sh (Rust crates), which each own what is
# specific to their format, and by rename-app.sh and render-page.sh. The caller sets
# HWNHUB_REPO_DIR to the root of the hwnhub clone before sourcing.
# The functions that work on the served files (channel_register_app and the
# others on apps.json, channel_copy_icons, channel_render_index) expect the gh-pages worktree as the
# current directory, or for hwnhub-dev its folder dev/ in it.

HWNHUB_REMOTE_URL="https://hawwwran.github.io/hwnhub/"
# The F-Droid repo's address is what phones store: changing it means adding the
# repo again on every one of them. F-Droid wants it to end in /repo.
HWNHUB_FDROID_URL="${HWNHUB_REMOTE_URL}fdroid/repo"
# SHA-256 of the certificate that signs the F-Droid repo's index. Not a secret:
# it is in the link that adds the repo to a phone, and publish-apk.sh checks
# the key it is about to sign with against it.
HWNHUB_FDROID_FINGERPRINT="9F54FFECF5AB76A015A71D9CC81F1F02D0DAB6C3CD9F928C70D94BD3568B71E5"
# The Cargo registry's index, as a `[registries]` entry names it. Every
# Cargo.lock that uses a crate from here records this address, and a published
# crate that depends on another one from here carries it too.
HWNHUB_CARGO_INDEX="sparse+${HWNHUB_REMOTE_URL}cargo/index/"
# hwnhub-dev: a second Flatpak remote in dev/ of the site, for dev builds of the
# same apps that only their owner installs (publish.sh --dev). It has an
# apps.json and a landing page of its own there.
HWNHUB_DEV_REMOTE_NAME="hwnhub-dev"
HWNHUB_DEV_REMOTE_URL="${HWNHUB_REMOTE_URL}dev/"

RED='\033[0;31m'
GREEN='\033[0;32m'
WHITE='\033[1;37m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
NC='\033[0m'

die()  { echo -e "${RED}error:${NC} $*" >&2; exit 1; }
info() { echo -e "${WHITE}$*${NC}"; }
ok()   { echo -e "  ${GREEN}$*${NC}"; }
warn() { echo -e "  ${YELLOW}$*${NC}"; }

# 0 when commit $1 is $2 or an ancestor of it, 1 when it is not. A git error
# (exit code above 1) must not pass for "not an ancestor".
channel_is_ancestor() {
    local status=0
    git -C "$HWNHUB_REPO_DIR" merge-base --is-ancestor "$1" "$2" || status=$?
    [ "$status" -le 1 ] || die "git cannot compare gh-pages with origin's (merge-base exit $status)"
    return "$status"
}

# The number of commits on the local gh-pages that origin never had: neither
# its gh-pages now ($1) nor the one this clone saw there before ($2, may be
# empty). The second matters after squash-gh-pages.sh, which replaces origin's
# history: the old commits were pushed, just no longer part of it.
channel_unpushed_count() {
    local seen=("$1")
    [ -z "$2" ] || seen+=("$2")
    git -C "$HWNHUB_REPO_DIR" rev-list --count refs/heads/gh-pages --not "${seen[@]}" \
        || die "git cannot compare the local gh-pages with origin's"
}

# Checks gh-pages out as a worktree at $1 and sets WORKTREE to it. Takes the
# branch from origin when it is there, makes an orphan branch when the channel
# has never been published.
channel_open_worktree() {
    WORKTREE="$1"
    local on_origin=0 has_local=0 reason origin_tip local_tip seen_before unpushed=0

    # A worktree left registered by a killed run would keep gh-pages checked out.
    git -C "$HWNHUB_REPO_DIR" worktree prune
    git -C "$HWNHUB_REPO_DIR" show-ref --verify --quiet refs/heads/gh-pages && has_local=1

    # The full ref name: "gh-pages" alone also matches a branch like backup/gh-pages.
    # Exit code 2 is "origin has no such branch"; anything else is a network or
    # login failure.
    reason=$(git -C "$HWNHUB_REPO_DIR" ls-remote --exit-code origin refs/heads/gh-pages 2>&1 >/dev/null) \
        || on_origin=$?
    reason=${reason%%$'\n'*}
    if [ "$on_origin" != 0 ] && [ "$on_origin" != 2 ]; then
        # Without a local branch the channel would pass for never published, and
        # the orphan branch made for that case could not be pushed over the real one.
        [ "$has_local" = 1 ] || die "cannot reach origin to look for gh-pages: $reason"
        warn "cannot reach origin ($reason); building on the local gh-pages"
    fi

    if [ "$on_origin" = 0 ]; then
        # Read before the fetch, which moves it.
        seen_before=$(git -C "$HWNHUB_REPO_DIR" rev-parse --verify --quiet refs/remotes/origin/gh-pages) \
            || seen_before=""
        info "Fetching gh-pages from origin..."
        git -C "$HWNHUB_REPO_DIR" fetch --quiet origin refs/heads/gh-pages \
            || die "failed to fetch gh-pages from origin"
        origin_tip=$(git -C "$HWNHUB_REPO_DIR" rev-parse --verify --quiet FETCH_HEAD) \
            || die "failed to read the fetched gh-pages"
        if [ "$has_local" = 1 ]; then
            local_tip=$(git -C "$HWNHUB_REPO_DIR" rev-parse --verify --quiet refs/heads/gh-pages) \
                || die "failed to read the local gh-pages"
            unpushed=$(channel_unpushed_count "$origin_tip" "$seen_before") || exit 1
        fi
        # A local branch with nothing origin lacks (behind, equal, or from before
        # a squash) is moved to origin's. One that is ahead holds a publish made
        # without --push and is built on. One with commits of its own that origin
        # has moved past could never be pushed.
        if [ "$has_local" = 0 ] || [ "$unpushed" = 0 ]; then
            if [ "$has_local" = 0 ] || [ "$local_tip" != "$origin_tip" ]; then
                git -C "$HWNHUB_REPO_DIR" branch --quiet --force gh-pages "$origin_tip" \
                    || die "failed to move the local gh-pages to origin's"
            fi
        elif ! channel_is_ancestor "$origin_tip" "$local_tip"; then
            die "the local gh-pages has $unpushed commit(s) origin never had, and origin's has moved on: rebase them onto origin's, or delete the branch (git branch -D gh-pages) and publish again"
        fi
        git -C "$HWNHUB_REPO_DIR" worktree add --quiet "$WORKTREE" gh-pages \
            || die "failed to check out gh-pages worktree"
        ok "worktree at $WORKTREE"
    elif [ "$has_local" = 1 ]; then
        git -C "$HWNHUB_REPO_DIR" worktree add --quiet "$WORKTREE" gh-pages \
            || die "failed to check out gh-pages worktree"
        ok "worktree at $WORKTREE (local-only branch — origin will be created on push)"
    else
        info "gh-pages branch missing — creating orphan worktree"
        git -C "$HWNHUB_REPO_DIR" worktree add --quiet --detach "$WORKTREE" \
            || die "failed to create worktree"
        git -C "$WORKTREE" checkout --orphan gh-pages \
            || die "failed to create the orphan gh-pages branch"
        git -C "$WORKTREE" rm -rf --quiet . 2>/dev/null || true
        ok "orphan gh-pages worktree at $WORKTREE"
    fi
}

# For the caller's EXIT trap. The commit, if one was made, stays on the local
# gh-pages branch.
channel_close_worktree() {
    [ -n "${WORKTREE:-}" ] && [ -d "$WORKTREE" ] && {
        git -C "$HWNHUB_REPO_DIR" worktree remove --force "$WORKTREE" >/dev/null 2>&1 || true
    }
}

# channel_register_app KIND APP_ID NAME VERSION [KEY=VALUE ...]
# Puts the app into apps.json, replacing its previous entry of the same KIND
# (the package format, "flatpak", "apk", "chrome" or "crate"): one app id may
# be published in more than one format. The KEY=VALUE pairs are what only that
# format has (branch and flatpakref; version_code and apk; extension_id, crx
# and update_url; description and crate). A crate's app id is its name.
channel_register_app() {
    [ -f apps.json ] || echo '[]' > apps.json

    python3 - "$@" <<'PYEOF' || die "failed to update apps.json"
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

kind, app_id, app_name, version = sys.argv[1:5]
path = Path("apps.json")
apps = json.loads(path.read_text() or "[]")

entry = {
    "app_id": app_id,
    "kind": kind,
    "name": app_name,
    "version": version,
    "updated": datetime.now(timezone.utc).strftime("%Y-%m-%d"),
}
entry.update(pair.split("=", 1) for pair in sys.argv[5:])

# Entries from before "kind" was recorded are all Flatpaks.
apps = [app for app in apps
        if (app["app_id"], app.get("kind", "flatpak")) != (app_id, kind)]
apps.append(entry)
apps.sort(key=lambda a: a["name"].lower())
path.write_text(json.dumps(apps, indent=2) + "\n")
PYEOF
    ok "apps.json updated"
}

# channel_unregister_app KIND APP_ID
# Takes the app's entry of that KIND out of apps.json. Returns 1 when it had
# none.
channel_unregister_app() {
    [ -f apps.json ] || return 1
    local status=0
    python3 - "$@" <<'PYEOF' || status=$?
import json
import sys
from pathlib import Path

kind, app_id = sys.argv[1:3]
path = Path("apps.json")
apps = json.loads(path.read_text() or "[]")
kept = [app for app in apps
        if (app["app_id"], app.get("kind", "flatpak")) != (app_id, kind)]
if len(kept) == len(apps):
    sys.exit(10)
path.write_text(json.dumps(kept, indent=2) + "\n")
PYEOF
    case "$status" in
        0) ok "apps.json: $2 removed" ;;
        10) return 1 ;;
        *) die "failed to update apps.json" ;;
    esac
}

# channel_lists_app APP_ID: 0 when apps.json has an entry of any kind for it.
channel_lists_app() {
    [ -f apps.json ] || return 1
    local status=0
    python3 - "$1" <<'PYEOF' || status=$?
import json
import sys
from pathlib import Path

apps = json.loads(Path("apps.json").read_text() or "[]")
sys.exit(0 if any(app["app_id"] == sys.argv[1] for app in apps) else 10)
PYEOF
    case "$status" in
        0) return 0 ;;
        10) return 1 ;;
        *) die "cannot read apps.json" ;;
    esac
}

# Channel icon: the landing page favicon and logo, Icon= in the .flatpakrepo
# and xa.icon in the signed summary all point into icons/.
channel_copy_icons() {
    mkdir -p icons
    cp "$HWNHUB_REPO_DIR"/assets/hwnhub-icon-*.png icons/ \
        || die "failed to copy channel icons into gh-pages"
}

# Landing page, re-rendered from apps.json so newly published apps show up.
# lib/page.py says which hubs it has and when each is shown. With "dev", it is
# hwnhub-dev's page, rendered in dev/.
channel_render_index() {
    if [ "${1:-}" = dev ]; then
        set -- --dev --remote-name "$HWNHUB_DEV_REMOTE_NAME" --channel-url "$HWNHUB_DEV_REMOTE_URL"
    else
        set -- --remote-name hwnhub --channel-url "$HWNHUB_REMOTE_URL"
    fi
    python3 -I "$HWNHUB_REPO_DIR/lib/page.py" "$@" \
        --templates "$HWNHUB_REPO_DIR/templates" \
        --fdroid-url "$HWNHUB_FDROID_URL" \
        --fdroid-fingerprint "$HWNHUB_FDROID_FINGERPRINT" \
        --cargo-index "$HWNHUB_CARGO_INDEX" || die "failed to render index.html"
    ok "index.html regenerated"
}

# Commits everything in the worktree as $1. Ends the script with exit 0 when
# the publish changed nothing, so the caller never pushes an empty commit.
channel_commit() {
    git -C "$WORKTREE" add -A || die "git add failed; nothing was committed"
    if git -C "$WORKTREE" diff --cached --quiet; then
        warn "no changes staged — already up to date?"
        exit 0
    fi

    git -C "$WORKTREE" -c user.name="hwnhub" -c user.email="hwnhub@hawwwran.dev" \
        commit -q -m "$1" || die "git commit failed; nothing was pushed"
    ok "committed on gh-pages"
}

# channel_push 1 pushes gh-pages; anything else says how to push by hand.
channel_push() {
    if [ "$1" = "1" ]; then
        info "Pushing gh-pages..."
        if ! git -C "$WORKTREE" push --quiet origin gh-pages; then
            die "git push failed — gh-pages stays on the local clone for inspection"
        fi
        ok "pushed"
    else
        warn "skipping push (re-run with --push to publish)"
        warn "gh-pages worktree has been removed by the trap; the commit lives on"
        warn "the local gh-pages branch. To push manually:"
        echo -e "    ${CYAN}git -C ${HWNHUB_REPO_DIR} push origin gh-pages${NC}"
    fi
}
