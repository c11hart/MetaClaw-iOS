#!/usr/bin/env python3
"""Build a dependency-free website from the app's offline help and policy text."""
import argparse
from html import escape
import os
from pathlib import Path
import re
import shutil

ROOT = Path(__file__).resolve().parent.parent
INFO = ROOT / "ClawLens/Information"
PAGES = {"privacy": "Privacy Policy", "terms": "Terms of Use", "support": "Support"}


def page_body(title):
    text = (INFO / (title + ".txt")).read_text(encoding="utf-8").strip()
    sections = []
    for block in text.split("\n\n"):
        heading, content = block.split("\n", 1)
        sections.append(f"<section><h2>{escape(heading)}</h2><p>{escape(content)}</p></section>")
    return "".join(sections)


CSS = """
:root{color-scheme:light dark;--ink:#132747;--sub:#415572;--paper:#f8fafc;--line:#d9e1ec;--accent:#b83e24}
@media(prefers-color-scheme:dark){:root{--ink:#f5f9ff;--sub:#c1cde1;--paper:#091425;--line:#293d59;--accent:#ff9374}}
*{box-sizing:border-box}body{margin:auto;max-width:68rem;padding:0 5vw;background:var(--paper);
color:var(--ink);font:1.1rem/1.6 -apple-system,BlinkMacSystemFont,system-ui,sans-serif}
header,footer,nav,.brand{display:flex;flex-wrap:wrap;align-items:center;gap:1.25rem}
header,footer{justify-content:space-between;padding:1.6rem 0;border-bottom:1px solid var(--line)}
footer{border-top:1px solid var(--line);border-bottom:0;color:var(--sub);font-size:.93rem}
nav{font-size:.98rem}.brand{text-decoration:none;font-weight:750;letter-spacing:-.03em;gap:.7rem}
img{border-radius:23%}a{color:inherit;text-underline-offset:.23em}a:hover,[aria-current]{color:var(--accent)}
main{max-width:43rem;margin:clamp(3rem,8vw,6rem) auto 5rem}h1{font-size:clamp(2.6rem,6vw,4.4rem);
line-height:1.06;letter-spacing:-.055em;margin:.6rem 0 2rem;text-wrap:balance}
h2{line-height:1.27;font-size:1.35rem;letter-spacing:-.02em;margin:0 0 .5rem}p{margin:.4rem 0 0;color:var(--sub)}
section{border-top:1px solid var(--line);padding:1.65rem 0}small{color:var(--accent);font-weight:750;
text-transform:uppercase;letter-spacing:.13em;font-size:.73rem}.lead{font-size:1.27rem;margin-bottom:2.5rem}
aside{padding:.6rem;background:#ffdbcd;color:#56251b;font-weight:650;text-align:center}a{overflow-wrap:anywhere}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--preview", action="store_true", help="Generate a visibly marked local preview")
    parser.add_argument("--glasses", action="store_true", help="Describe the glasses-enabled edition instead")
    parser.add_argument("--out", type=Path, default=ROOT / ".release/site")
    args = parser.parse_args()
    email = os.environ.get("CLAWLENS_SUPPORT_EMAIL", "").strip()
    if args.preview:
        contact = "Add a support mailbox before publishing."
    else:
        if not re.fullmatch(r"[A-Za-z0-9_.+-]+@[a-z0-9.-]+\.[a-z]{2,}", email) or re.search(
            r"(?:@|\.)(?:example\.(?:com|org|net)|example|test|invalid)$", email
        ):
            parser.error("Set CLAWLENS_SUPPORT_EMAIL to a monitored public mailbox or use --preview.")
        contact = f'<a href="mailto:{escape(email)}">{escape(email)}</a>'
    out = args.out
    out.mkdir(exist_ok=True, parents=True)
    shutil.copyfile(ROOT / "ClawLens/Assets.xcassets/AppIcon.appiconset/ClawLens.png", out / "icon.png")
    (out / "style.css").write_text(CSS)
    variant = "iOS with smart glasses" if args.glasses else "iPhone"
    pages = {"": ("Your OpenClaw assistant on " + variant + ".",
                  '<p class="lead">Ask by voice or text, hear the reply and keep your own gateway. '
                  'You’ll need access to an OpenClaw gateway to chat.</p>' + page_body("Support"))}
    for slug, title in PAGES.items():
        pages[slug] = (title, page_body(slug.title()))
    if args.glasses:
        pages["privacy"] = (PAGES["privacy"], pages["privacy"][1] + page_body("Wearables"))
    for slug, (title, body) in pages.items():
        prefix = "../" if slug else "./"
        index = "index.html" if args.preview else ""
        nav = " ".join(f'<a href="{prefix}{key}/{index}"' + (' aria-current="page"' if key == slug else '')
                       + f'>{name}</a>' for key, name in PAGES.items())
        warning = "<aside>Private release preview · Do not publish</aside>" if args.preview else ""
        path = out / slug
        path.mkdir(exist_ok=True, parents=True)
        (path / "index.html").write_text(f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title} · ClawLens</title><link rel="icon" href="{prefix}icon.png">
<link href="{prefix}style.css" rel="stylesheet"></head>
<body>{warning}<header><a class="brand" href="{prefix}{index}"><img alt="" width="44" height="44" src="{prefix}icon.png">ClawLens</a>
<nav aria-label="Information">{nav}</nav></header>
<main><small>ClawLens for {variant}</small><h1>{title}</h1>{body}
<section><h2>Contact support</h2><p>{contact}</p></section></main>
<footer>ClawLens · Independent OpenClaw client <a href="{prefix}support/{index}">Get help</a></footer></body></html>
""", encoding="utf-8")
    print("Generated 4 pages for " + variant + (" (preview)" if args.preview else ""))


if __name__ == "__main__":
    main()
