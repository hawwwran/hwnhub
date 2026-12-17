# The Flatpak side of the channel that more than one script needs: which of
# the two OSTree repos on gh-pages a run works on, the signing key, and the
# signed summary that ends every change to a repo.
#
# Sourced after lib/channel.sh by publish.sh and rename-app.sh. The functions
# that work on a repo (flatpak_fix_ref_dirs, flatpak_update_summary) expect its
# folder on gh-pages as the current directory.

HWNHUB_ICON_URL="${HWNHUB_REMOTE_URL}icons/hwnhub-icon-128x128.png"
HWNHUB_HOMEPAGE="https://github.com/hawwwran/hwnhub"

# flatpak_select_repo [dev]
# Sets REPO_FOLDER, the repo's folder on gh-pages, and REMOTE_NAME, REMOTE_URL
# and REMOTE_COMMENT, the remote users add for it: hwnhub's at the root, or with
# "dev" hwnhub-dev's in dev/.
flatpak_select_repo() {
    if [ "${1:-}" = dev ]; then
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
}

# flatpak_long_key KEY
# Prints the full long ID of the secret key KEY: flatpak-builder accepts short
# IDs, but apps.json and the summary carry the canonical form, for auditability.
flatpak_long_key() {
    gpg --list-secret-keys "$1" >/dev/null 2>&1 \
        || die "no secret GPG key matching '$1' (see README for one-time setup)"
    local long
    long=$(gpg --list-secret-keys --keyid-format LONG --with-colons "$1" \
        | awk -F: '/^sec/ {print $5; exit}')
    [ -n "$long" ] || die "couldn't resolve long key ID for $1"
    echo "$long"
}

# Git doesn't track empty directories, so refs/remotes/ and refs/mirrors/
# disappear from gh-pages between publishes. `build-update-repo
# --generate-static-deltas` then fails with "opendir(refs/remotes): No such
# file or directory" when it tries to enumerate every ref kind. Recreate them
# unconditionally — cheap, idempotent, fixes the failure for good.
flatpak_fix_ref_dirs() {
    mkdir -p refs/heads refs/remotes refs/mirrors || die "cannot make the repo's refs/ folders"
}

# flatpak_update_summary KEY_LONG
# Regenerates the signed summary, the AppStream catalog and the static deltas.
# --prune removes what no ref reaches any more; --prune-depth=2 keeps each
# app's current build and the two before it, which is what an update's static
# delta and a downgrade (flatpak update --commit, Flatpal) can go back to.
# Without --prune the depth does nothing, and every build stayed for good.
# The title/comment/homepage/icon go into the signed summary as xa.* keys, and
# clients copy them into their local remote config on every metadata refresh.
# Without them a remote keeps whatever title it was created with: the bundle
# file name for a .flatpak install, the app name for a .flatpakref install.
flatpak_update_summary() {
    info "Regenerating AppStream summary and static deltas..."
    flatpak build-update-repo \
        --gpg-sign="$1" \
        --title="$REMOTE_NAME" \
        --comment="$REMOTE_COMMENT" \
        --homepage="$HWNHUB_HOMEPAGE" \
        --icon="$HWNHUB_ICON_URL" \
        --generate-static-deltas \
        --prune \
        --prune-depth=2 \
        . || die "flatpak build-update-repo failed"
    ok "summary signed and updated"
}
