#!/usr/bin/env python3
# Copyright (C) 2026 The Nimble Commander-Fork Authors. Subject to GNU General Public License version 3.
"""Regenerate appcast.xml from the GitHub releases of the fork.

The appcast is the Sparkle update feed served from the root of the 'main' branch. It lists the
latest tagged stable release, with the enclosure pointing at its DMG asset on GitHub. Every
enclosure is signed with the Sparkle EdDSA key and the signature is embedded into the item.

Usage:
    Scripts/update_appcast.py                    # regenerate appcast.xml
    Scripts/update_appcast.py --dry-run          # print the feed to stdout only
    Scripts/update_appcast.py --tag v2.0         # use another stable tag

The private key is read from ~/.sparkle-fork/ed25519.key by default (override with --key-file or
the SPARKLE_ED_KEY_FILE environment variable). It must never be committed - the public counterpart
lives in NimbleCommander-NonMAS-Info.plist as SUPublicEDKey.
"""

import argparse
import base64
import email.utils
import hashlib
import json
import os
import re
import plistlib
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from xml.sax.saxutils import escape

REPO = "cfanmaoli/nimble-commander"
API = f"https://api.github.com/repos/{REPO}"
DEFAULT_KEY_FILE = Path.home() / ".sparkle-fork" / "ed25519.key"
DEFAULT_CACHE = Path.home() / ".cache" / "nc-fork-appcast"
# Build 4719 (v2.1.0) switched CFBundleIdentifier from info.filesmanager.Files to
# io.github.cfanmaoli.NCFork. Sparkle refuses in-place installation across different bundle IDs,
# so pre-4719 installs are shown an informational update pointing to GitHub Releases.
BUNDLE_ID_TRANSITION_BUILD = "4719"

RELEASE_NOTES_STYLE = """<style>
:root { color-scheme: light dark; }
body {
  font: 12.5px/1.5 -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
  margin: 10px 14px 14px;
  color: #1d1d1f;
}
h2 { font-size: 13.5px; font-weight: 600; margin: 12px 0 5px; }
h3 { font-size: 12.5px; font-weight: 600; margin: 10px 0 4px; color: #3a3a3c; }
p { margin: 4px 0 7px; }
ul { margin: 3px 0 8px; padding-left: 18px; }
li { margin: 2.5px 0; }
blockquote {
  margin: 0 0 10px;
  padding: 8px 10px;
  border-left: 3px solid #007aff;
  border-radius: 6px;
  background: rgba(0, 122, 255, 0.08);
}
blockquote p:last-child, blockquote ul:last-child { margin-bottom: 0; }
code {
  font: 11.5px/1.4 ui-monospace, SFMono-Regular, Menlo, monospace;
  padding: 1px 4px;
  border-radius: 4px;
  background: rgba(127, 127, 127, 0.14);
}
pre {
  margin: 6px 0 8px;
  padding: 7px 9px;
  border-radius: 6px;
  background: rgba(127, 127, 127, 0.12);
  overflow-x: auto;
}
pre code { padding: 0; background: none; }
a { color: #007aff; text-decoration: none; }
@media (prefers-color-scheme: dark) {
  body { color: #f5f5f7; }
  h3 { color: #d1d1d6; }
  blockquote { border-left-color: #0a84ff; background: rgba(10, 132, 255, 0.15); }
  code { background: rgba(255, 255, 255, 0.12); }
  pre { background: rgba(255, 255, 255, 0.09); }
  a { color: #409cff; }
}
</style>"""


def run(args, **kwargs):
    return subprocess.run(args, check=True, capture_output=True, text=True, **kwargs)


def fetch_releases():
    """Return the releases of the repository, newest first."""
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    url = f"{API}/releases?per_page=50"
    request = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json"})
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)
    except Exception:
        if shutil.which("gh") is None:
            raise
        out = run(["gh", "api", f"repos/{REPO}/releases?per_page=50"]).stdout
        return json.loads(out)


def version_tuple(tag):
    """Sortable version key; a trailing letter makes a follow-up release newer (1.9.3a > 1.9.3)."""
    match = re.fullmatch(r"v?(\d+)\.(\d+)(?:\.(\d+))?([A-Za-z]*)", tag)
    if not match:
        return (0, 0, 0, 0, "")
    major, minor, patch, suffix = match.groups()
    return (int(major), int(minor), int(patch or 0), 0 if not suffix else 1, suffix.lower())


def pick_release(releases, wanted_tag):
    stable = [r for r in releases if not r["draft"] and not r["prerelease"] and r["tag_name"].startswith("v")]
    if wanted_tag:
        stable = [r for r in stable if r["tag_name"] == wanted_tag]
    if not stable:
        sys.exit("no stable release found")
    stable.sort(key=lambda r: version_tuple(r["tag_name"]), reverse=True)
    return stable[0]


def download(asset, cache):
    # Key the cached file by the GitHub asset ID: the rolling nightly reuses one asset name, so a
    # name-only cache could sign yesterday's DMG while linking today's. The digest (when the API
    # provides one) is verified as well, so a replaced asset with the same size is not reused.
    key = f"{asset.get('id', 'unknown')}-{asset['name']}"
    target = cache / key
    cache.mkdir(parents=True, exist_ok=True)
    if target.exists() and target.stat().st_size == asset["size"]:
        digest = asset.get("digest")
        if digest is None or digest == "sha256:" + hashlib.sha256(target.read_bytes()).hexdigest():
            return target
    print(f"downloading {asset['name']}", file=sys.stderr)
    tmp = target.with_suffix(target.suffix + ".part")
    with urllib.request.urlopen(asset["browser_download_url"], timeout=600) as response, open(tmp, "wb") as out:
        shutil.copyfileobj(response, out)
    expected_digest = asset.get("digest")
    if expected_digest is not None:
        actual_digest = "sha256:" + hashlib.sha256(tmp.read_bytes()).hexdigest()
        if actual_digest != expected_digest:
            tmp.unlink(missing_ok=True)
            sys.exit(f"digest mismatch for {asset['name']}")
    tmp.rename(target)
    return target


def read_bundle_versions(dmg):
    """Mount the DMG and read the version keys of the application bundle inside it."""
    mount = tempfile.mkdtemp(prefix="nc-appcast-")
    attached = False
    try:
        run(["hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", mount, str(dmg)])
        attached = True
        for path in Path(mount).glob("*.app/Contents/Info.plist"):
            with open(path, "rb") as file:
                info = plistlib.load(file)
            if info.get("CFBundleIdentifier") != "io.github.cfanmaoli.NCFork":
                continue
            return {
                "version": str(info["CFBundleVersion"]),
                "short_version": str(info.get("CFBundleShortVersionString", "")),
                "minimum_system": str(info.get("LSMinimumSystemVersion", "14.0")),
            }
        sys.exit(f"no application bundle inside {dmg}")
    finally:
        if attached:
            try:
                run(["hdiutil", "detach", mount])
            except subprocess.CalledProcessError:
                pass
        shutil.rmtree(mount, ignore_errors=True)


def sign(key_file, sign_update, archive):
    if sign_update and shutil.which(sign_update) is not None:
        out = run([sign_update, "--ed-key-file", str(key_file), "-p", str(archive)]).stdout.strip()
        if not out:
            sys.exit(f"sign_update produced no signature for {archive}")
        return out

    # Fallback: sign raw archive bytes with OpenSSL Ed25519 (RFC 8032) and self-verify.
    raw_key = base64.b64decode(Path(key_file).read_text(encoding="utf-8").strip())
    if len(raw_key) < 32:
        sys.exit(f"unexpected Ed25519 key length in {key_file}")
    pkcs8 = bytes.fromhex("302e020100300506032b657004220420") + raw_key[:32]
    pem = (
        "-----BEGIN PRIVATE KEY-----\n"
        + base64.b64encode(pkcs8).decode("ascii")
        + "\n-----END PRIVATE KEY-----\n"
    )
    with tempfile.NamedTemporaryFile("w", delete=False) as kf:
        kf.write(pem)
        key_path = kf.name
    pub_path = None
    sig_path = None
    try:
        pub_pem = subprocess.run(
            ["openssl", "pkey", "-in", key_path, "-pubout"],
            check=True,
            capture_output=True,
        ).stdout
        with tempfile.NamedTemporaryFile("wb", delete=False) as pf:
            pf.write(pub_pem)
            pub_path = pf.name
        sig = subprocess.run(
            ["openssl", "pkeyutl", "-sign", "-inkey", key_path, "-rawin", "-in", str(archive)],
            check=True,
            capture_output=True,
        ).stdout
        with tempfile.NamedTemporaryFile("wb", delete=False) as sf:
            sf.write(sig)
            sig_path = sf.name
        subprocess.run(
            [
                "openssl",
                "pkeyutl",
                "-verify",
                "-pubin",
                "-inkey",
                pub_path,
                "-rawin",
                "-in",
                str(archive),
                "-sigfile",
                sig_path,
            ],
            check=True,
            capture_output=True,
        )
        return base64.b64encode(sig).decode("ascii")
    finally:
        for path in (key_path, pub_path, sig_path):
            if path and os.path.exists(path):
                os.unlink(path)


def format_inline_markdown(text):
    """Convert a line of Markdown inline syntax (code, bold, italic, links) to escaped HTML."""
    code_tokens = []

    def stash_code(match):
        code_tokens.append(f"<code>{escape(match.group(1))}</code>")
        return f"\x00CODE{len(code_tokens) - 1}\x00"

    s = re.sub(r"`([^`]+)`", stash_code, text)
    s = escape(s)
    s = re.sub(r"\[([^\]]+)\]\((https?://[^)]+)\)", r'<a href="\2">\1</a>', s)
    s = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", s)
    s = re.sub(r"(?<!\*)\*([^*]+)\*(?!\*)", r"<em>\1</em>", s)
    for idx, token in enumerate(code_tokens):
        s = s.replace(f"\x00CODE{idx}\x00", token)
    return s


def markdown_to_html(md_text):
    """Convert simple GitHub Release Markdown to clean HTML for Sparkle's WebView."""
    lines = md_text.replace("\r\n", "\n").splitlines()
    out = []
    in_ul = False
    in_quote = False
    in_quote_ul = False
    in_code = False
    code_lines = []

    def close_ul():
        nonlocal in_ul
        if in_ul:
            out.append("</ul>")
            in_ul = False

    def close_quote():
        nonlocal in_quote, in_quote_ul
        if in_quote_ul:
            out.append("</ul>")
            in_quote_ul = False
        if in_quote:
            out.append("</blockquote>")
            in_quote = False

    for raw in lines:
        stripped = raw.strip()
        if stripped.startswith("```"):
            close_ul()
            close_quote()
            if in_code:
                out.append(f"<pre><code>{escape(chr(10).join(code_lines))}</code></pre>")
                code_lines = []
                in_code = False
            else:
                in_code = True
            continue
        if in_code:
            code_lines.append(raw)
            continue
        if not stripped or stripped == "---":
            close_ul()
            close_quote()
            continue
        if stripped.startswith(">"):
            close_ul()
            if not in_quote:
                out.append("<blockquote>")
                in_quote = True
            q = stripped[1:].strip()
            if not q:
                if in_quote_ul:
                    out.append("</ul>")
                    in_quote_ul = False
                continue
            if q.startswith("- "):
                if not in_quote_ul:
                    out.append("<ul>")
                    in_quote_ul = True
                out.append(f"<li>{format_inline_markdown(q[2:].strip())}</li>")
            else:
                if in_quote_ul:
                    out.append("</ul>")
                    in_quote_ul = False
                out.append(f"<p>{format_inline_markdown(q)}</p>")
            continue

        close_quote()
        if stripped.startswith("### "):
            close_ul()
            out.append(f"<h3>{format_inline_markdown(stripped[4:].strip())}</h3>")
        elif stripped.startswith("## "):
            close_ul()
            out.append(f"<h2>{format_inline_markdown(stripped[3:].strip())}</h2>")
        elif stripped.startswith("# "):
            close_ul()
        elif stripped.startswith("- "):
            if not in_ul:
                out.append("<ul>")
                in_ul = True
            out.append(f"<li>{format_inline_markdown(stripped[2:].strip())}</li>")
        else:
            close_ul()
            out.append(f"<p>{format_inline_markdown(stripped)}</p>")

    if in_code and code_lines:
        out.append(f"<pre><code>{escape(chr(10).join(code_lines))}</code></pre>")
    close_ul()
    close_quote()
    return RELEASE_NOTES_STYLE + "\n" + "\n".join(out)


def split_bilingual_notes(body):
    """Return list of (xml_lang_or_None, markdown_section) for localized Sparkle descriptions."""
    body = (body or "").replace("\r\n", "\n").strip()
    if not body:
        return []
    zh_marker = re.search(r"^##\s+更新亮点.*$", body, re.M)
    en_marker = re.search(r"^##\s+Highlights\b.*$", body, re.M)
    if zh_marker and en_marker and zh_marker.start() < en_marker.start():
        preamble = body[: zh_marker.start()].strip()
        # Keep only the blockquote callout from preamble for Chinese notes (skip H1 title).
        zh_preamble_lines = [ln for ln in preamble.splitlines() if ln.strip().startswith(">")]
        zh_preamble = "\n".join(zh_preamble_lines).strip()
        tail_marker = re.search(r"^###\s+Requirements & Checksum.*$", body[en_marker.start() :], re.M)
        if tail_marker:
            en_end = en_marker.start() + tail_marker.start()
            tail = body[en_end:].strip()
        else:
            en_end = len(body)
            tail = ""
        zh_body = body[zh_marker.end() : en_marker.start()].strip().rstrip("-").strip()
        en_body = body[en_marker.end() : en_end].strip()
        zh_md = "\n\n".join(p for p in (zh_preamble, zh_body, tail) if p)
        en_md = "\n\n".join(p for p in (en_body, tail) if p)
        return [("en", en_md), ("zh-Hans", zh_md)]
    return [(None, body)]


def wrap_cdata(html_text):
    return "<![CDATA[\n" + html_text.replace("]]>", "]]]]><![CDATA[>") + "\n]]>"


def make_item(release, cache, key_file, sign_update):
    assets = [a for a in release["assets"] if a["name"].endswith(".dmg")]
    if not assets:
        sys.exit(f"release {release['tag_name']} has no .dmg asset")
    asset = assets[0]
    dmg = download(asset, cache)
    info = read_bundle_versions(dmg)
    signature = sign(key_file, sign_update, dmg)
    published = datetime.fromisoformat(release["published_at"].replace("Z", "+00:00"))
    lines = [
        "    <item>",
        f"      <title>{escape(release['name'] or release['tag_name'])}</title>",
        f"      <link>{escape(release['html_url'])}</link>",
        f"      <pubDate>{email.utils.format_datetime(published.astimezone(timezone.utc))}</pubDate>",
        f"      <sparkle:version>{info['version']}</sparkle:version>",
        f"      <sparkle:shortVersionString>{escape(info['short_version'])}</sparkle:shortVersionString>",
        f"      <sparkle:minimumSystemVersion>{escape(info['minimum_system'])}</sparkle:minimumSystemVersion>",
        f"      <sparkle:fullReleaseNotesLink>{escape(release['html_url'])}</sparkle:fullReleaseNotesLink>",
        "      <sparkle:informationalUpdate>",
        f"        <sparkle:belowVersion>{BUNDLE_ID_TRANSITION_BUILD}</sparkle:belowVersion>",
        "      </sparkle:informationalUpdate>",
    ]
    for lang, md_section in split_bilingual_notes(release.get("body", "")):
        lang_attr = f' xml:lang="{lang}"' if lang else ""
        html = markdown_to_html(md_section)
        lines.append(f"      <description{lang_attr}>{wrap_cdata(html)}</description>")
    lines += [
        f"      <enclosure url=\"{escape(asset['browser_download_url'])}\"",
        f"                 sparkle:edSignature=\"{signature}\"",
        f"                 length=\"{asset['size']}\"",
        '                 type="application/octet-stream" />',
        "    </item>",
    ]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", default=None, help="use this stable tag instead of the latest one")
    parser.add_argument("--key-file", default=os.environ.get("SPARKLE_ED_KEY_FILE", str(DEFAULT_KEY_FILE)))
    parser.add_argument("--sign-update", default=os.environ.get("SPARKLE_SIGN_UPDATE", "sign_update"))
    parser.add_argument("--cache", default=str(DEFAULT_CACHE))
    parser.add_argument("--out", default=str(Path(__file__).resolve().parent.parent / "appcast.xml"))
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    if not Path(args.key_file).is_file():
        sys.exit(f"the Sparkle private key {args.key_file} does not exist")
    if shutil.which(args.sign_update) is None and shutil.which("openssl") is None:
        sys.exit(f"neither {args.sign_update!r} nor 'openssl' is on PATH")

    stable = pick_release(fetch_releases(), args.tag)
    cache = Path(args.cache)

    items = [make_item(stable, cache, args.key_file, args.sign_update)]

    feed = [
        '<?xml version="1.0" encoding="utf-8"?>',
        '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">',
        "  <channel>",
        "    <title>NC Fork</title>",
        f"    <link>https://github.com/{REPO}</link>",
        "    <description>Update feed for NC Fork. The enclosures point at the DMG assets",
        "      of the tagged GitHub releases of the fork.</description>",
        "    <language>en</language>",
    ]
    feed += items
    feed += ["  </channel>", "</rss>", ""]
    text = "\n".join(feed)

    if args.dry_run:
        print(text)
    else:
        Path(args.out).write_text(text, encoding="utf-8")
        print(f"wrote {args.out}")


if __name__ == "__main__":
    main()
