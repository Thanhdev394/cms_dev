#!/usr/bin/env python3
"""Apply school branding and a Top K marker to the CMS ranking dashboard."""

from __future__ import annotations

import argparse
import html
from pathlib import Path
import re
import shutil
import sys


HTML_SCRIPT_START = '<script id="LCOJ-CMS-TopK">'
CSS_START = "/* LCOJ-CMS-BEGIN */"
CSS_END = "/* LCOJ-CMS-END */"
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def find_static_dir(repo_root: Path) -> Path:
    candidates = (
        repo_root / "cms" / "ranking" / "static",
        repo_root / "cmsranking" / "static",
    )
    for candidate in candidates:
        page_exists = (candidate / "index.html").is_file() or (candidate / "Ranking.html").is_file()
        if page_exists and (candidate / "Ranking.css").is_file():
            return candidate
    choices = ", ".join(str(item) for item in candidates)
    raise FileNotFoundError("Could not find ranking static files in: " + choices)


def replace_marked_block(text: str, start: str, end: str) -> str:
    pattern = re.compile(re.escape(start) + r".*?" + re.escape(end), re.S)
    return pattern.sub("", text).rstrip()


def top_k_script(top_k: int) -> str:
    return f'''{HTML_SCRIPT_START}
(function() {{
    var topK = {top_k};
    function updateTopK() {{
        var rows = document.querySelectorAll("#Scoreboard_body tr.user");
        for (var i = 0; i < rows.length; i++) {{
            rows[i].classList.toggle("lcoj-top-k", i < topK);
            rows[i].classList.toggle("lcoj-top-k-last", topK > 0 && i === topK - 1);
        }}
    }}
    function start() {{
        var body = document.getElementById("Scoreboard_body");
        if (!body) {{
            return;
        }}
        updateTopK();
        var observer = new MutationObserver(function() {{
            window.requestAnimationFrame(updateTopK);
        }});
        observer.observe(body, {{childList: true, subtree: true, characterData: true}});
    }}
    if (document.readyState === "loading") {{
        document.addEventListener("DOMContentLoaded", start, {{once: true}});
    }} else {{
        start();
    }}
}})();
</script>'''


def apply_branding(static_dir: Path, title: str, top_k: int, logo: Path | None) -> None:
    html_path = static_dir / ("index.html" if (static_dir / "index.html").is_file() else "Ranking.html")
    css_path = static_dir / "Ranking.css"
    page = html_path.read_text(encoding="utf-8")
    css = css_path.read_text(encoding="utf-8")
    title_text = html.escape(title, quote=False)

    page = re.sub(
        r'<script id="LCOJ-CMS-TopK">.*?</script>',
        "",
        page,
        flags=re.S,
    )
    page = re.sub(
        r'<div id="LCOJContestTitle">.*?</div>',
        "",
        page,
        flags=re.S,
    )
    if re.search(r"<title>.*?</title>", page, flags=re.S | re.I):
        page = re.sub(
            r"<title>.*?</title>",
            "<title>" + title_text + "</title>",
            page,
            count=1,
            flags=re.S | re.I,
        )
    else:
        page = re.sub(
            r"</head>",
            "<title>" + title_text + "</title>\n</head>",
            page,
            count=1,
            flags=re.I,
        )

    upper_panel = '<div id="UpperPanel">'
    if upper_panel not in page:
        raise ValueError("Could not locate the ranking header in index.html")
    heading = '<div id="LCOJContestTitle">' + title_text + "</div>"
    page = page.replace(upper_panel, upper_panel + "\n                " + heading, 1)

    if logo is not None:
        logo_bytes = logo.read_bytes()
        if not logo_bytes.startswith(PNG_SIGNATURE):
            raise ValueError("The logo file must be a PNG image.")
        image_dir = static_dir / "img"
        image_dir.mkdir(parents=True, exist_ok=True)
        logo_destination = image_dir / "school_logo.png"
        if logo.resolve() != logo_destination.resolve():
            shutil.copyfile(logo, logo_destination)
        logo_match = re.search(r'<img\s+src="[^"]+"\s+alt="Logo"\s*/?>', page)
        if not logo_match:
            raise ValueError("Could not locate the ranking logo in index.html")
        page = page[:logo_match.start()] + '<img src="img/school_logo.png" alt="Logo" />' + page[logo_match.end():]

    script = top_k_script(top_k)
    body_end = page.lower().rfind("</body>")
    if body_end < 0:
        raise ValueError("Could not find </body> in index.html")
    page = page[:body_end] + "        " + script + "\n    " + page[body_end:]

    css = replace_marked_block(css, CSS_START, CSS_END)
    css_block = f'''{CSS_START}
#LogoPanel img {{
    height: 48px;
    width: auto;
    max-height: 48px;
    max-width: 160px;
    margin-left: 10px;
}}

#LCOJContestTitle {{
    position: absolute;
    top: 8px;
    left: 245px;
    right: 230px;
    overflow: hidden;
    color: #18324b;
    font-size: 22px;
    font-weight: 700;
    line-height: 28px;
    text-overflow: ellipsis;
    white-space: nowrap;
}}

#Scoreboard_body tr.lcoj-top-k td {{
    background-color: #e5f4e8 !important;
}}

#Scoreboard_body tr.lcoj-top-k-last td {{
    border-bottom: 3px solid #278447 !important;
}}
{CSS_END}'''
    css = css.rstrip() + "\n\n" + css_block + "\n"
    html_path.write_text(page, encoding="utf-8")
    css_path.write_text(css, encoding="utf-8")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Brand the CMS RankingWebServer static dashboard."
    )
    parser.add_argument("--logo", type=Path, help="school logo in PNG format")
    parser.add_argument("--title", default="LCOJ-CMS", help="contest title")
    parser.add_argument("--top-k", type=int, default=0, help="number of leading rows to highlight")
    parser.add_argument(
        "--repo-root",
        type=Path,
        help=argparse.SUPPRESS,
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if args.top_k < 0:
        print("ERROR: --top-k must be zero or greater.", file=sys.stderr)
        return 2
    if args.logo is not None and not args.logo.is_file():
        print("ERROR: logo file does not exist: " + str(args.logo), file=sys.stderr)
        return 2
    repo_root = args.repo_root or Path(__file__).resolve().parents[2]
    try:
        static_dir = find_static_dir(repo_root.resolve())
        apply_branding(static_dir, args.title, args.top_k, args.logo)
    except (OSError, ValueError) as error:
        print("ERROR: " + str(error), file=sys.stderr)
        return 1
    print("Ranking dashboard branding updated.")
    print("Static directory: " + str(static_dir))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
