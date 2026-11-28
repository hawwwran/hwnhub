# The channel side of a publish: the gh-pages worktree, the app registry
# (apps.json), the landing page, and the commit and push that end a publish.
#
# Sourced by publish.sh, which owns what is specific to Flatpak. The caller sets
# HWNHUB_REPO_DIR to the root of the hwnhub clone before sourcing. The functions
# that work on the served files (channel_register_app, channel_copy_icons,
# channel_render_index) expect the gh-pages worktree as the current directory.

HWNHUB_REMOTE_URL="https://hawwwran.github.io/hwnhub/"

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

# Checks gh-pages out as a worktree at $1 and sets WORKTREE to it. Takes the
# branch from origin when it is there, makes an orphan branch when the channel
# has never been published.
channel_open_worktree() {
    WORKTREE="$1"
    local on_origin=0 has_local=0 reason origin_tip local_tip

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
        info "Fetching gh-pages from origin..."
        git -C "$HWNHUB_REPO_DIR" fetch --quiet origin refs/heads/gh-pages \
            || die "failed to fetch gh-pages from origin"
        origin_tip=$(git -C "$HWNHUB_REPO_DIR" rev-parse --verify --quiet FETCH_HEAD) \
            || die "failed to read the fetched gh-pages"
        if [ "$has_local" = 1 ]; then
            local_tip=$(git -C "$HWNHUB_REPO_DIR" rev-parse --verify --quiet refs/heads/gh-pages) \
                || die "failed to read the local gh-pages"
        fi
        if [ "$has_local" = 0 ] || { [ "$local_tip" != "$origin_tip" ] && channel_is_ancestor "$local_tip" "$origin_tip"; }; then
            git -C "$HWNHUB_REPO_DIR" branch --quiet --force gh-pages "$origin_tip" \
                || die "failed to move the local gh-pages to origin's"
        elif [ "$local_tip" != "$origin_tip" ] && ! channel_is_ancestor "$origin_tip" "$local_tip"; then
            # A local branch that is only ahead holds a publish made without
            # --push and is built on. One that has diverged could never be pushed.
            die "the local gh-pages has diverged from origin's: rebase it onto origin's, or delete it (git branch -D gh-pages) and publish again"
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
# (the package format, "flatpak"): one app id may be published in more than one
# format. The KEY=VALUE pairs are what only that format has (branch,
# flatpakref).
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

# Channel icon: the landing page favicon and logo, Icon= in the .flatpakrepo
# and xa.icon in the signed summary all point into icons/.
channel_copy_icons() {
    mkdir -p icons
    cp "$HWNHUB_REPO_DIR"/assets/hwnhub-icon-*.png icons/ \
        || die "failed to copy channel icons into gh-pages"
}

# Landing page, re-rendered from apps.json so newly published apps show up.
channel_render_index() {
    python3 - "$HWNHUB_REPO_DIR/templates/index.html.tmpl" <<'PYEOF' || die "failed to render index.html"
import html
import json
import sys
from pathlib import Path

tmpl = Path(sys.argv[1]).read_text()
apps = json.loads(Path("apps.json").read_text())

if not apps:
    block = '    <p class="empty">No apps published yet.</p>'
else:
    lines = []
    for app in apps:
        lines.append('    <div class="app">')
        lines.append(f'      <span class="app-name">{html.escape(app["name"])}</span>')
        lines.append(f'      <span class="app-version">{html.escape(app["version"])}</span>')
        if "flatpakref" in app:
            lines.append(
                f'      <a class="app-ref" href="{html.escape(app["flatpakref"])}">install</a>'
            )
        lines.append('    </div>')
    block = "\n".join(lines)

Path("index.html").write_text(tmpl.replace("@APP_LIST@", block))
PYEOF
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
