<img src="assets/hwnhub-icon-256x256.png" alt="hwnhub icon: a raven in front of a wall of boxes" width="128" align="right">

# hwnhub

A self-hosted channel for `hawwwran`'s apps and libraries. It has four hubs,
one per format:

- **Linux:** a Flatpak remote. Install one app from here and the rest show up in
  GNOME Software's search automatically.
- **Android:** an F-Droid repo. Add it to an F-Droid client once, and the client
  lists the apps and keeps them updated.
- **Chrome:** extensions that come with an app. The app sets one up, and Chrome
  keeps it updated from here.
- **Rust:** a Cargo registry. Name it once in Cargo's configuration, and a
  project takes crates from here as it does from crates.io.

- Channel URL: <https://hawwwran.github.io/hwnhub/>
- F-Droid repo: <https://hawwwran.github.io/hwnhub/fdroid/repo>
- Cargo registry: `sparse+https://hawwwran.github.io/hwnhub/cargo/index/`
- Apps currently in the channel are listed on the channel page.

## Layout

This repo carries the **tooling** on `main` and the **served channel** on
`gh-pages`. Two distinct things, one project:

| Branch     | Contents                                                                   | Who reads it        |
|------------|----------------------------------------------------------------------------|---------------------|
| `main`     | `publish.sh` (Flatpak), `publish-apk.sh` (Android), `publish-crx.sh` (Chrome), `publish-crate.sh` (Rust), `rename-app.sh`, `render-page.sh`, `squash-gh-pages.sh`, `lib/`, templates, channel icon (`assets/`), this README | Release scripts |
| `gh-pages` | OSTree repo, per-app `.flatpakref`, public GPG key, dev builds (`dev/`), F-Droid repo (`fdroid/`), Chrome extensions (`chrome/`), Cargo registry (`cargo/`), `apps.json`, `index.html` | End users via Pages |

On `gh-pages` the Flatpak side sits at the root and the Android side under
`fdroid/`: `fdroid/repo/` is what phones read (APKs, icons, the signed index),
`fdroid/metadata/` holds each app's texts, which `fdroid` needs to rebuild the
index for every app whenever one of them is published. Each Chrome extension
has a folder `chrome/<app-id>/` with its CRX and `updates.xml`, the update
manifest Chrome reads. The Cargo registry is `cargo/`: the index in
`cargo/index/` (`config.json` and a file per crate, such as
`cargo/index/ta/sk/tasket-probe`) and the packages under `cargo/crates/`.
`dev/` is hwnhub-dev, a second OSTree repo with its own `.flatpakref` files,
`hwnhub-dev.flatpakrepo`, `apps.json` and `index.html`, for dev builds of the
same apps (see Dev builds below).

The landing page has a tab per hub, and `index.html#android` opens that hub's
tab. A hub is an entry in `HUBS` in `lib/page.py` and a panel in
`templates/hubs/`; a new format adds both, and a publish script of its own.
hwnhub-dev's page (`lib/page.py --dev`) is the same page with only its Flatpak
dev builds, the panel `templates/hubs/flatpak-dev.html`, and a twist that marks
it as dev: tape along the top and a `dev` brick beside the name.

## Installing an app from this channel

### Linux

End-user flow — no setup required:

```bash
flatpak install https://hawwwran.github.io/hwnhub/io.github.hawwwran.flatpal.flatpakref
```

That adds the `hwnhub` remote on first install. After that, `flatpak update` and
GNOME Software pick up new releases automatically, and any other app published
here appears in search.

### Android

Install an F-Droid client on the phone, then open the "add the repo" link on the
[channel page](https://hawwwran.github.io/hwnhub/), or give the client the repo
address by hand:

```
https://hawwwran.github.io/hwnhub/fdroid/repo
```

The client shows the fingerprint of the repo's signing key before it adds the
repo. It should read:

```
9F54FFECF5AB76A015A71D9CC81F1F02D0DAB6C3CD9F928C70D94BD3568B71E5
```

### Chrome

An extension is set up by its app. On Linux, Chrome takes an extension from
outside the Chrome Web Store when a file
`/usr/share/google-chrome/extensions/<extension-id>.json` names its update
manifest:

```json
{ "external_update_url": "https://hawwwran.github.io/hwnhub/chrome/<app-id>/updates.xml" }
```

Chrome installs it at its next start and then looks for updates at that
address on its own schedule.

### Rust

Name the registry once, in the project's `.cargo/config.toml` or in
`~/.cargo/config.toml`:

```toml
[registries.hwnhub]
index = "sparse+https://hawwwran.github.io/hwnhub/cargo/index/"
```

Then depend on a crate with `registry = "hwnhub"`:

```toml
[dependencies]
tasket-probe = { version = "0.1.0", registry = "hwnhub" }
```

## Publishing a new release

### Flatpak

Run `./publish.sh` from a clone of `main`. It expects a checked-out app source
tree, a manifest, and a GPG key ID. It builds the Flatpak, signs it, updates the
`gh-pages` branch, and pushes.

```
./publish.sh \
  --source-dir /path/to/app/checkout \
  --manifest io.github.hawwwran.flatpal.dev.yaml \
  --app-id io.github.hawwwran.flatpal \
  --app-name "Flatpal" \
  --version 0.2.1 \
  --gpg-key <KEYID>
```

In practice this is invoked by each app's `release-*.sh` script, not by hand.

Each app keeps its current build and the two before it in the channel, for
updates by static delta and for downgrades; older builds are pruned on the next
publish. Debug symbols (`runtime/<id>.Debug`) are not published.

#### Dev builds (hwnhub-dev)

`publish.sh --dev` publishes into hwnhub-dev, the OSTree repo in `dev/`, instead:
a build of the same app ID and branch that only the owner installs, such as one
that holds Tasket's widget picker. It leaves hwnhub's `apps.json` and landing
page alone and lists the build on hwnhub-dev's own, in `dev/`:
https://hawwwran.github.io/hwnhub/dev/, which hwnhub's page does not link to. An
app's release can publish both from the same tag: the standard build, then the
dev build with `--dev`.

To use the dev build of an installed app, add the remote once and install the
app again from it. Its data in `~/.var/app/<app-id>` stays, and its updates come
from hwnhub-dev from then on:

```bash
flatpak remote-add --if-not-exists hwnhub-dev https://hawwwran.github.io/hwnhub/dev/hwnhub-dev.flatpakrepo
flatpak install --reinstall hwnhub-dev com.hawwwran.notteams
```

`flatpak install --reinstall <remote> <app-id>` with hwnhub's remote goes back to
the standard build: `flatpak remotes --columns=name,url` shows which name has the
URL `https://hawwwran.github.io/hwnhub/`. For an app installed per user, add
`--user` to the commands.

#### Renaming an app

An app that moves to a new app ID is published under the new ID like a new
app. Then `rename-app.sh` retires the old one in its favor:

```
./rename-app.sh --from <old-id> --to <new-id> --gpg-key <KEYID>          # commits on the local gh-pages
./rename-app.sh --from <old-id> --to <new-id> --gpg-key <KEYID> --push   # and pushes it
```

Each ref of the old app gets a new commit with the same files, marked
end-of-life with a rebase to the new app ID. On its next update an installed
copy is replaced by the new app. When the new app first starts, Flatpak moves the
old app's data in `~/.var/app/<old-id>` over to the new ID and leaves a link
under the old one. The old app leaves `apps.json`, the landing page and the
AppStream catalog, and its `.flatpakref` and icon are deleted. Its
refs stay: installed copies learn of the rebase from them, so they stay for as
long as someone may still have the old app.

The script refuses while the new app is not in the same repo. With `--dev` it
works on hwnhub-dev; an app published into both needs a run for each. Software
centres also look for the old ID in the new app itself: `<replaces>` in its
AppStream data, `X-Flatpak-RenamedFrom` in its desktop file.

### Android

Run `./publish-apk.sh` from a clone of `main` with an APK that is already built
and signed with the app's own key:

```
./publish-apk.sh \
  --apk /path/to/StrumBook-0.2.0-release.apk \
  --app-id com.hawwwran.strumbook \
  --app-name "StrumBook" \
  --version 0.2.0 \
  --cert-sha256 <SHA-256 of the app's signing certificate> \
  --metadata-dir /path/to/app/fastlane/metadata/android
```

It checks that the APK is that app, at that version, signed with that
certificate and not a debug build, replaces the app's previous APK, regenerates
and signs the repo index, and commits to `gh-pages`. Like `publish.sh` it pushes
only with `--push`.

Only the latest version of an app is served. The previous APK leaves the tree
but stays in the history of `gh-pages` until the history is squashed (below).

`--metadata-dir` is a folder with one folder per locale, in the layout F-Droid
and fastlane share. `en-US/summary.txt` is required (80 characters at most);
`en-US/description.txt` (4000) and `en-US/title.txt` (50) are optional.
`en-US/images/icon.png` is the icon the client shows; without it the app has
none there, unless the APK's launcher icon is a plain PNG. What the client
shows as "what's new" for this version (500) is
`en-US/changelogs/<versionCode>.txt`, or the file given as `--changelog-file`.

#### A new Android app

Before its first publish an app needs:

1. Its own signing key, backed up. Android replaces an installed app only with
   one signed by the same key.
2. The SHA-256 fingerprint of that key's certificate, for `--cert-sha256`:
   `apksigner verify --print-certs app-release.apk`.
3. Its package name registered with that fingerprint in Google's Android
   developer verification, where that is enforced. An app that is not
   registered installs on a certified phone only through Android's "advanced
   flow" or over adb.

### Chrome extension

Run `./publish-crx.sh` from a clone of `main` with a CRX that is already packed
and signed with the extension's own key:

```
./publish-crx.sh \
  --crx /path/to/tasket-0.2.0.crx \
  --app-id com.hawwwran.tasket \
  --app-name "Tasket" \
  --version 0.2.0 \
  --extension-id <the id the extension's key gives it>
```

It checks every signature in the CRX, and that it is that extension, at that
version, with the channel's update manifest as its `update_url`. It refuses a
version lower than the published one, and different contents under the
published version: Chrome only installs a higher version. It then replaces the
extension's previous CRX, writes `updates.xml` with the new one's SHA-256, and
commits to `gh-pages`. Like the other scripts it pushes only with `--push`.

`lib/crx.py pack` makes the CRX from the extension's built folder;
`google-chrome --pack-extension=<folder> --pack-extension-key=<key>` makes the
same kind of package.

#### A new Chrome extension

Before its first publish an extension needs:

1. Its own key, made once and backed up, outside the app's repository:

   ```bash
   (umask 077; openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out extension-key.pem)
   python3 lib/crx.py id extension-key.pem   # the extension id, for --extension-id
   ```

   The key decides the extension's id. Chrome takes an update only from a
   package with the same id, so losing the key means a new extension that
   every machine has to install again.
2. In its manifest, `"update_url":
   "https://hawwwran.github.io/hwnhub/chrome/<app-id>/updates.xml"`. Without
   it Chrome looks for updates in the Chrome Web Store, which does not know the
   extension.

### Rust crate

Run `./publish-crate.sh` from a clone of `main` with a package that
`cargo package` made:

```
./publish-crate.sh \
  --crate /path/to/target/package/tasket-probe-0.1.0.crate \
  --version 0.1.0
```

It reads the crate's name, version and dependencies from the manifest inside
the package, copies the package to `cargo/crates/<name>/`, adds its line to the
crate's index file, and commits to `gh-pages`. Like the other scripts it pushes
only with `--push`.

The registry is plain files, so there is no `cargo publish`, no `cargo yank`
and no `cargo search`. What the script holds to:

- A published version is never replaced or removed: every `Cargo.lock` names
  the package by its SHA-256, and Cargo refuses a download that does not match.
  The same package published again changes nothing; other contents under a
  published version are refused.
- A dependency comes from crates.io or from this registry. One from this
  registry has to be published first.
- Names follow the rules of crates.io, and two names may not differ only in
  case or in `-` and `_`.

Let `cargo package` verify the package (no `--no-verify`): it writes the
`.crate` even when the build of it fails, and the script cannot tell.

A crate that depends on another crate here needs the `[registries.hwnhub]`
entry above when it is packaged. Cargo writes the registry's address into the
packaged manifest, so that address, `HWNHUB_CARGO_INDEX` in `lib/channel.sh`,
must never change.

### Re-rendering the landing page

Every publish renders `index.html` as its last step, so a change to
`templates/` or `lib/page.py` shows on the channel only after the next release
of some app. To bring it there without one (hwnhub-dev's page included, once
`dev/apps.json` exists):

```
./render-page.sh          # renders and commits on the local gh-pages
./render-page.sh --push   # and pushes it
```

### Squashing the history of gh-pages

Every publish adds a commit to `gh-pages`, and what it replaces (an old APK or
CRX, a pruned Flatpak build) stays in the history, which every release script clones.
Crates are never replaced, so every version of each stays in the tree.
Now and then, cut it back to one commit holding the current files:

```
./squash-gh-pages.sh          # shows commits and sizes, changes nothing
./squash-gh-pages.sh --push   # replaces the history and force-pushes it
```

What the channel serves does not change. The push is a force-push with a lease,
so it fails instead of losing a release that pushed `gh-pages` meanwhile. Run it
when no release is running. Afterwards a clone with an older local `gh-pages`
branch cannot publish from it; delete that branch (`git branch -D gh-pages`).
The clone the script runs in is moved along. GitHub drops the old objects from
its own storage on its own schedule, so the repository size it reports falls
later than clones shrink.

## One-time setup: F-Droid repo key

The index of the F-Droid repo is signed with a key of its own, apart from the
apps' keys. `publish-apk.sh` looks for it in `~/.config/hwnhub/fdroid/`:
`keystore.p12` and, beside it, `keystore-pass` holding the keystore's password.
Neither file is ever copied into a worktree. To create them:

```bash
mkdir -p ~/.config/hwnhub/fdroid && chmod 700 ~/.config/hwnhub/fdroid
cd ~/.config/hwnhub/fdroid
(umask 077; head -c 32 /dev/urandom | base64 | tr -d '\n' > keystore-pass)
HWNHUB_FDROID_KEYSTOREPASS="$(cat keystore-pass)" keytool -genkey \
  -keystore keystore.p12 -storetype pkcs12 -alias hwnhub \
  -keyalg RSA -keysize 4096 -sigalg SHA256withRSA -validity 10000 \
  -storepass:env HWNHUB_FDROID_KEYSTOREPASS -keypass:env HWNHUB_FDROID_KEYSTOREPASS \
  -dname 'CN=hwnhub, OU=F-Droid'
chmod 600 keystore.p12
```

Back both files up. If the key is lost, no app loses its data (APKs carry the
app's own signature), but every phone has to remove the repo and add it again
with the new key. The fingerprint of the key in use is
`HWNHUB_FDROID_FINGERPRINT` in `lib/channel.sh`; `publish-apk.sh` refuses to
sign with any other key.

The index is made by `fdroid` from
[fdroidserver](https://gitlab.com/fdroid/fdroidserver):

```bash
pipx install 'fdroidserver==2.4.5' \
  --pip-args="--uploaded-prior-to=$(date -u -d '14 days ago' +%FT%TZ)"
```

The date keeps its dependencies, which are not pinned, to releases that have
been out for two weeks.

## One-time setup: GPG key

The repo is signed so users get update-time tamper detection. Generate once,
keep the secret offline:

```bash
gpg --quick-gen-key 'hwnhub <hwnhub@hawwwran.dev>' rsa4096 sign 5y
gpg --list-keys --keyid-format LONG hwnhub
# note the long key ID (16 hex chars after `rsa4096/`)
```

Export the public key into the served repo on first publish — `publish.sh`
handles this. Back the secret key up separately; if it's lost, the channel has
to be re-keyed and all users have to re-add the remote.

## How updates reach users

### Linux

1. `publish.sh` rebuilds the OSTree repo on `gh-pages` with the new commit.
2. `flatpak build-update-repo` regenerates `summary` + `appstream2/` so GNOME
   Software's metadata fetcher sees the new version.
3. The user's machine refreshes the AppStream catalog (GNOME Software does this
   on its normal cadence; CLI users hit it with `flatpak update --appstream`).
4. The update appears in the Updates view, alongside Flathub updates.

No per-update user action. Same UX as Flathub.

### Android

1. `publish-apk.sh` puts the new APK into `fdroid/repo/` on `gh-pages` and
   `fdroid update` writes a new signed index beside it.
2. The F-Droid client on the phone fetches the index on its own schedule and
   sees a higher `versionCode` than the installed one.
3. The client offers the update, or installs it without asking where Android
   and the client allow that for apps the client installed itself.

### Chrome

1. `publish-crx.sh` puts the new CRX into `chrome/<app-id>/` on `gh-pages` and
   points `updates.xml` at it.
2. Chrome reads the `update_url` of each extension every few hours and sees a
   higher version than the installed one.
3. It downloads the CRX, checks that it is signed with the extension's key,
   and installs it without asking.

### Rust

1. `publish-crate.sh` puts the new package into `cargo/crates/` on `gh-pages`
   and adds its line to the crate's index file.
2. Cargo reads that file when a project resolves its dependencies, and sees
   the new version.
3. A project gets it when its version requirement allows it and its
   `Cargo.lock` is updated (`cargo update`). Nothing updates by itself.
