#!/usr/bin/env python3
"""Renders the channel's landing page, index.html, from apps.json.

The page has one tab per hub: a format the channel serves, with its own list
and its own instructions. A hub is an entry in HUBS and a panel in
templates/hubs/; nothing else on the page knows the formats. Run from the
gh-pages worktree, which holds apps.json and the served files that decide
whether a hub is shown.

With --dev it renders hwnhub-dev's page instead, run from dev/ with the
apps.json there: the same page with only the Flatpak dev builds, and a twist
that tells the two apart.
"""

import argparse
import html
import json
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Callable

REGISTRY_NAME = "hwnhub"


@dataclass(frozen=True)
class Hub:
    # The "kind" of its entries in apps.json.
    kind: str
    # The tab's address, index.html#<slug>, and the panel's id.
    slug: str
    tab: str
    # The apps.json key an entry's link points to, and the link's text.
    link_key: str
    link_text: str
    empty: str
    # Whether the hub is on the page: its instructions name files that exist
    # only once something was published in that format.
    is_served: Callable[[list], bool]
    # What an entry shows under its row, as HTML.
    detail: Callable[[dict], str] = lambda entry: ""
    # Where an entry's icon would be, from the page's folder. The row shows it
    # when the file is there, and the first letter of the name when not.
    icon: Callable[[dict], str] = lambda entry: ""
    # Its panel in templates/hubs/, when that is not named after the kind.
    panel: str = ""


def crate_detail(entry):
    line = f'{entry["name"]} = {{ version = "{entry["version"]}", registry = "{REGISTRY_NAME}" }}'
    described = entry.get("description", "").strip()
    summary = f"<p>{html.escape(described)}</p>" if described else ""
    return f"{summary}<pre><code>{html.escape(line)}</code></pre>"


def channel_icon(entry):
    # publish.sh puts a Flatpak's icon here: icons/ at the root for hwnhub, and
    # for hwnhub-dev in dev/icons/, which is icons/ from its page.
    return f"icons/{entry['app_id']}.png"


FLATPAK = Hub("flatpak", "flatpak", "Flatpak", "flatpakref", "install",
              "No apps published yet.",
              # The channel's root is the Flatpak remote.
              lambda apps: True,
              icon=channel_icon)

HUBS = [
    FLATPAK,
    Hub("apk", "android", "Android", "apk", "APK",
        "No apps published yet.",
        lambda apps: Path("fdroid/repo/entry.jar").exists(),
        # F-Droid's copy of the icon in the APK.
        icon=lambda entry: f"fdroid/repo/{entry['app_id']}/en-US/icon.png"),
    Hub("chrome", "chrome", "Chrome", "crx", "CRX",
        "No extensions published yet.",
        lambda apps: any(app.get("kind") == "chrome" for app in apps),
        # An extension brings no icon of its own; one that shares a Flatpak's
        # app ID shows that app's.
        icon=channel_icon),
    Hub("crate", "rust", "Rust", "crate", ".crate",
        "No crates published yet.",
        lambda apps: Path("cargo/index/config.json").exists(),
        crate_detail),
]

# hwnhub-dev's page: its Flatpak dev builds, and how to switch an installed
# app to one.
DEV_HUBS = [replace(FLATPAK, empty="No dev builds published yet.", panel="flatpak-dev")]


def entries_of(hub, apps):
    # Entries from before "kind" was recorded are all Flatpaks.
    return [app for app in apps if app.get("kind", "flatpak") == hub.kind]


def item_icon(hub, entry):
    path = hub.icon(entry)
    if path and Path(path).is_file():
        return f'<img class="item-icon" src="{html.escape(path)}" alt="" width="40" height="40">'
    letter = html.escape(entry["name"][:1].upper())
    return f'<span class="item-icon letter" aria-hidden="true">{letter}</span>'


def item_list(hub, entries):
    if not entries:
        return f'      <p class="empty">{html.escape(hub.empty)}</p>'
    lines = []
    for entry in entries:
        lines.append('      <div class="item">')
        lines.append(f'        {item_icon(hub, entry)}')
        lines.append('        <div class="item-title">')
        lines.append(f'          <span class="item-name">{html.escape(entry["name"])}</span>')
        # A crate's ID is its name again. On a narrow screen it breaks after a dot.
        app_id = entry.get("app_id", "")
        if app_id and app_id != entry["name"]:
            breakable = html.escape(app_id).replace(".", ".<wbr>")
            lines.append(f'          <code class="item-id">{breakable}</code>')
        lines.append('        </div>')
        lines.append(f'        <span class="item-version">{html.escape(entry["version"])}</span>')
        lines.append(f'        <span class="item-updated">{html.escape(entry.get("updated", ""))}</span>')
        if hub.link_key in entry:
            lines.append(
                f'        <a class="item-link" href="{html.escape(entry[hub.link_key])}">'
                f'{html.escape(hub.link_text)}</a>'
            )
        detail = hub.detail(entry)
        if detail:
            lines.append(f'        <div class="item-detail">{detail}</div>')
        lines.append('      </div>')
    return "\n".join(lines)


def tab(hub, count):
    return (f'      <a href="#{hub.slug}" data-hub="{hub.slug}">'
            f'{html.escape(hub.tab)} <span class="count">{count}</span></a>')


def panel(hub, entries, templates):
    body = (templates / "hubs" / f"{hub.panel or hub.kind}.html").read_text()
    body = body.replace("@ITEMS@", item_list(hub, entries)).rstrip("\n")
    return f'    <section class="hub" id="{hub.slug}">\n{body}\n    </section>'


def render(templates, apps, values, hubs=HUBS):
    served = [hub for hub in hubs if hub.is_served(apps)]
    listed = [(hub, entries_of(hub, apps)) for hub in served]
    page = (templates / "index.html.tmpl").read_text()
    page = (page
            .replace("@TABS@", "\n".join(tab(hub, len(entries)) for hub, entries in listed))
            .replace("@PANELS@", "\n\n".join(panel(hub, entries, templates) for hub, entries in listed)))
    for name, value in values.items():
        page = page.replace(f"@{name}@", value)
    return page


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--templates", required=True, type=Path)
    parser.add_argument("--dev", action="store_true",
                        help="render hwnhub-dev's page, from dev/")
    # The Flatpak remote the page is for: its name and its address.
    parser.add_argument("--remote-name", required=True)
    parser.add_argument("--channel-url", required=True)
    parser.add_argument("--fdroid-url", required=True)
    parser.add_argument("--fdroid-fingerprint", required=True)
    parser.add_argument("--cargo-index", required=True)
    args = parser.parse_args()

    apps = json.loads(Path("apps.json").read_text())

    # fdroid.link hands the address behind the # to the F-Droid client on the
    # phone; a browser never sends that part to the server.
    add_link = f"https://fdroid.link/#{args.fdroid_url}?fingerprint={args.fdroid_fingerprint}"
    # In pairs, 8 to a line: that is what fits a phone's screen without scrolling.
    fingerprint = args.fdroid_fingerprint
    pairs = [fingerprint[i:i + 2] for i in range(0, len(fingerprint), 2)]
    spaced = "\n".join(" ".join(pairs[i:i + 8]) for i in range(0, len(pairs), 8))

    name = html.escape(args.remote_name, quote=False)
    if args.dev:
        hubs = DEV_HUBS
        header = {
            "PAGE": "dev",
            "HEADING": 'hwnhub <span class="dev-tag">dev</span>',
            "TAGLINE": "Dev builds of hawwwran's apps, for their owner.",
            # The channel's icons are at the site's root, one folder up.
            "ICONS": "../icons/",
        }
    else:
        hubs = HUBS
        header = {
            "PAGE": "main",
            "HEADING": name,
            "TAGLINE": "A self-hosted channel for hawwwran's software.",
            "ICONS": "icons/",
        }

    page = render(args.templates, apps, {
        **header,
        "TITLE": name,
        "REMOTE_NAME": name,
        "CHANNEL_URL": html.escape(args.channel_url),
        "FDROID_ADD_LINK": html.escape(add_link),
        "FDROID_URL": html.escape(args.fdroid_url),
        "FDROID_FINGERPRINT": spaced,
        "CARGO_INDEX": html.escape(args.cargo_index),
        "REGISTRY_NAME": REGISTRY_NAME,
    }, hubs)
    Path("index.html").write_text(page)


if __name__ == "__main__":
    main()
