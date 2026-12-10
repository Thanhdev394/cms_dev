#!/usr/bin/env python3
"""Create CMS contestant accounts and print A4 desk cards."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile

from fpdf import FPDF


PASSWORD_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789"
COLUMNS = 2
ROWS = 4
CARDS_PER_PAGE = COLUMNS * ROWS


def yaml_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def make_password() -> str:
    return "".join(secrets.choice(PASSWORD_ALPHABET) for _ in range(6))


def find_font(explicit: Path | None) -> Path | None:
    candidates = [explicit] if explicit else []
    candidates.extend([
        Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"),
        Path("/usr/share/fonts/truetype/liberation2/LiberationSans-Regular.ttf"),
        Path("/mnt/c/Windows/Fonts/arial.ttf"),
    ])
    for candidate in candidates:
        if candidate is not None and candidate.is_file():
            return candidate
    return None


def validate_server_host(value: str) -> str:
    if not value or any(char in value for char in "/?#@ "):
        raise ValueError("--server-ip must be a host name or IP address without a URL scheme or path.")
    try:
        import ipaddress
        parsed = ipaddress.ip_address(value)
        return f"[{value}]" if parsed.version == 6 else value
    except ValueError:
        if not re.fullmatch(r"[A-Za-z0-9.-]+", value):
            raise ValueError("--server-ip is not a valid IP address or host name.")
        return value


def create_import_tree(
    directory: Path,
    accounts: list[tuple[str, str]],
) -> None:
    users = []
    for username, password in accounts:
        users.append(
            "  - username: " + yaml_string(username) + "\n"
            "    password: " + yaml_string(password) + "\n"
            "    first_name: " + yaml_string(username) + "\n"
            "    last_name: " + yaml_string(username)
        )
        (directory / username).mkdir()
    lines = [
        "name: account_batch",
        "description: Temporary account import batch",
        "tasks: []",
        "token_mode: disabled",
        "users:",
        *users,
    ]
    (directory / "contest.yaml").write_text("\n".join(lines) + "\n", encoding="utf-8")


def run_cms_import(
    accounts: list[tuple[str, str]],
    contest_id: int,
    command: str | None,
    config: Path | None,
) -> None:
    importer = command or shutil.which("cmsImportUser")
    if importer is None:
        raise FileNotFoundError("cmsImportUser is not on PATH; activate the CMS virtualenv or pass --no-import.")
    environment = os.environ.copy()
    if config is not None:
        environment["CMS_CONFIG"] = str(config.resolve())
    with tempfile.TemporaryDirectory(prefix="lcoj-cms-users-") as temporary:
        root = Path(temporary)
        create_import_tree(root, accounts)
        subprocess.run(
            [importer, "--all", "--contest-id", str(contest_id), "--loader", "italy_yaml", str(root)],
            check=True,
            env=environment,
        )

    try:
        from cms.db import Participation, SessionGen, User
    except ImportError as error:
        raise RuntimeError("Could not import CMS database modules to verify imported accounts.") from error
    with SessionGen() as session:
        usernames = [username for username, _ in accounts]
        imported_users = (
            session.query(User.username)
            .filter(User.username.in_(usernames))
            .all()
        )
        imported_participations = (
            session.query(Participation)
            .join(Participation.user)
            .filter(Participation.contest_id == contest_id)
            .filter(User.username.in_(usernames))
            .count()
        )
    found_usernames = {row[0] for row in imported_users}
    missing = [username for username in usernames if username not in found_usernames]
    if missing or imported_participations != len(accounts):
        detail = ", ".join(missing) if missing else "participations were not created"
        raise RuntimeError("CMS user import verification failed: " + detail)


def write_multicell(pdf: FPDF, text: str, x: float, y: float, width: float, height: float) -> float:
    original_left = pdf.l_margin
    original_right = pdf.r_margin
    left = x
    right = pdf.w - (x + width)
    pdf.set_left_margin(left)
    pdf.set_right_margin(right)
    pdf.set_y(y)
    pdf.set_x(pdf.l_margin)
    pdf.multi_cell(w=pdf.epw, h=height, text=text, border=0, align="L")
    result_y = pdf.get_y()
    pdf.set_left_margin(original_left)
    pdf.set_right_margin(original_right)
    return result_y


def make_pdf(
    output: Path,
    accounts: list[tuple[str, str]],
    contest_name: str,
    server_host: str,
    font_path: Path | None,
) -> None:
    output.parent.mkdir(parents=True, exist_ok=True)
    pdf = FPDF(orientation="P", unit="mm", format="A4")
    pdf.set_title(contest_name)
    pdf.set_author("LCOJ-CMS")
    pdf.set_margins(8, 10, 8)
    pdf.set_auto_page_break(auto=False, margin=8)
    if font_path is not None:
        pdf.add_font("LCOJ", "", str(font_path))
        family = "LCOJ"
    else:
        family = "Helvetica"
        strings = [contest_name, server_host]
        if any(not value.isascii() for value in strings):
            raise RuntimeError("A Unicode TTF font is required for non-ASCII text; install fonts-dejavu-core or pass --font.")

    page_width = pdf.w - pdf.l_margin - pdf.r_margin
    page_height = pdf.h - pdf.t_margin - pdf.b_margin
    gap = 3.0
    card_width = (page_width - gap * (COLUMNS - 1)) / COLUMNS
    card_height = (page_height - gap * (ROWS - 1)) / ROWS
    card_url = "http://" + server_host + ":8888"

    for start in range(0, len(accounts), CARDS_PER_PAGE):
        pdf.add_page()
        page_accounts = accounts[start:start + CARDS_PER_PAGE]
        for offset, (username, password) in enumerate(page_accounts):
            row = offset // COLUMNS
            column = offset % COLUMNS
            x = pdf.l_margin + column * (card_width + gap)
            y = pdf.t_margin + row * (card_height + gap)
            pdf.set_draw_color(100, 100, 100)
            pdf.set_line_width(0.25)
            pdf.rect(x, y, card_width, card_height)

            padding = 5.0
            content_x = x + padding
            content_width = card_width - padding * 2
            cursor_y = y + padding
            pdf.set_font(family, size=13)
            cursor_y = write_multicell(
                pdf, "Tên kỳ thi: " + contest_name, content_x, cursor_y,
                content_width, 5.8,
            ) + 1.2
            pdf.set_font(family, size=11)
            cursor_y = write_multicell(
                pdf, "SBD: " + username, content_x, cursor_y,
                content_width, 5.2,
            ) + 0.6
            cursor_y = write_multicell(
                pdf, "Mật khẩu: " + password, content_x, cursor_y,
                content_width, 5.2,
            ) + 0.6
            write_multicell(
                pdf, "Link thi: " + card_url, content_x, cursor_y,
                content_width, 5.0,
            )

    pdf.output(str(output))


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Generate CMS contestant users and A4 desk cards.")
    parser.add_argument("--count", type=int, required=True, help="number of contestants")
    parser.add_argument("--contest-id", type=int, help="CMS contest id")
    parser.add_argument("--prefix", default="TS", help="username prefix")
    parser.add_argument("--pdf-out", type=Path, required=True, help="A4 credentials PDF path")
    parser.add_argument("--contest-name", default="LCOJ-CMS", help="contest name printed on each card")
    parser.add_argument("--server-ip", default="127.0.0.1", help="LAN host name or IP used in the contestant URL")
    parser.add_argument("--font", type=Path, help="Unicode TTF font used in the PDF")
    parser.add_argument("--config", type=Path, help="CMS TOML config path")
    parser.add_argument("--cms-import-user", help="cmsImportUser executable path")
    parser.add_argument("--no-import", action="store_true", help="only generate the PDF")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    try:
        if args.count < 1:
            raise ValueError("--count must be a positive integer.")
        if not args.no_import and (args.contest_id is None or args.contest_id < 1):
            raise ValueError("--contest-id must be a positive integer unless --no-import is used.")
        if not re.fullmatch(r"[A-Za-z0-9_-]+", args.prefix):
            raise ValueError("--prefix must contain only ASCII letters, digits, '_' or '-'.")
        if args.config is not None:
            os.environ["CMS_CONFIG"] = str(args.config.resolve())
        server_host = validate_server_host(args.server_ip)
        padding = max(2, len(str(args.count)))
        accounts = [
            (f"{args.prefix}{index:0{padding}d}", make_password())
            for index in range(1, args.count + 1)
        ]
        font_path = find_font(args.font)

        if not args.no_import:
            run_cms_import(accounts, args.contest_id, args.cms_import_user, args.config)
        make_pdf(args.pdf_out, accounts, args.contest_name, server_host, font_path)
        print(f"Generated {len(accounts)} account card(s).")
        print("PDF: " + str(args.pdf_out.resolve()))
        return 0
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        print("ERROR: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
