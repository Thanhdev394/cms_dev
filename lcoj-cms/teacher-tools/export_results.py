#!/usr/bin/env python3
"""Export the CMS final scores to UTF-8 CSV and optional Excel."""

from __future__ import annotations

import argparse
import csv
import math
import os
from pathlib import Path
import sys


CSV_HEADERS = ["Hạng", "SBD"]
CSV_TOTAL_HEADER = "Tổng điểm"
CSV_RESULT_HEADER = "Kết quả"
SELECTED_TEXT = "TRUNG TUYEN"
TIE_WARNING = "CANH BAO DONG DIEM"


def score_equal(left: float, right: float) -> bool:
    return math.isclose(left, right, rel_tol=0.0, abs_tol=1e-9)


def score_for_participation(participation, task, task_score_function) -> float:
    score, _partial = task_score_function(participation, task)
    if score is None:
        return 0.0
    return round(float(score), task.score_precision)


def load_rows(contest_id: int, include_hidden: bool):
    from cms.db import Contest, SessionGen
    from cms.grading.scoring import task_score

    with SessionGen() as session:
        contest = session.query(Contest).filter(Contest.id == contest_id).first()
        if contest is None:
            raise ValueError(f"CMS contest id {contest_id} does not exist.")
        tasks = sorted(
            contest.tasks,
            key=lambda task: (task.num if task.num is not None else 0, task.name.casefold()),
        )
        participations = [
            participation for participation in contest.participations
            if include_hidden or not participation.hidden
        ]
        records = []
        for participation in participations:
            task_scores = [
                score_for_participation(participation, task, task_score)
                for task in tasks
            ]
            total = round(sum(task_scores), contest.score_precision)
            records.append({
                "username": participation.user.username,
                "first_name": participation.user.first_name,
                "last_name": participation.user.last_name,
                "task_scores": task_scores,
                "total": total,
            })
        task_names = [task.name for task in tasks]

    records.sort(
        key=lambda record: (
            -record["total"],
            record["username"].casefold(),
            record["last_name"].casefold(),
            record["first_name"].casefold(),
        )
    )
    rank = 0
    prior_score = None
    for position, record in enumerate(records, start=1):
        if prior_score is None or not score_equal(record["total"], prior_score):
            rank = position
        record["rank"] = rank
        prior_score = record["total"]
    return task_names, records


def make_output_rows(task_names, records, top_k: int):
    tie_positions: set[int] = set()
    if 0 < top_k < len(records) and score_equal(
        records[top_k - 1]["total"], records[top_k]["total"]
    ):
        boundary_score = records[top_k - 1]["total"]
        first_tied = top_k - 1
        last_tied = top_k
        while first_tied > 0 and score_equal(
            records[first_tied - 1]["total"], boundary_score
        ):
            first_tied -= 1
        while last_tied + 1 < len(records) and score_equal(
            records[last_tied + 1]["total"], boundary_score
        ):
            last_tied += 1
        tie_positions = set(range(first_tied + 1, last_tied + 2))

    output = []
    for position, record in enumerate(records, start=1):
        selected = position <= top_k
        at_tie_boundary = position in tie_positions
        result = SELECTED_TEXT if selected else ""
        if at_tie_boundary:
            result = (result + "; " if result else "") + TIE_WARNING
        row = {
            "Hạng": record["rank"],
            "SBD": record["username"],
        }
        for task_name, score in zip(task_names, record["task_scores"]):
            row["Điểm - " + task_name] = score
        row[CSV_TOTAL_HEADER] = record["total"]
        row[CSV_RESULT_HEADER] = result
        output.append((row, selected, at_tie_boundary))
    headers = [*CSV_HEADERS]
    headers.extend("Điểm - " + task_name for task_name in task_names)
    headers.extend([CSV_TOTAL_HEADER, CSV_RESULT_HEADER])
    return headers, output


def write_csv(path: Path, headers: list[str], rows) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8-sig", newline="") as output_file:
        writer = csv.DictWriter(output_file, fieldnames=headers, extrasaction="ignore")
        writer.writeheader()
        for row, _selected, _warning in rows:
            writer.writerow(row)


def write_excel(path: Path, headers: list[str], rows) -> None:
    try:
        from openpyxl import Workbook
        from openpyxl.styles import Font, PatternFill
    except ImportError as error:
        raise RuntimeError("Install openpyxl or pass --no-xlsx to skip Excel output.") from error

    path.parent.mkdir(parents=True, exist_ok=True)
    workbook = Workbook()
    sheet = workbook.active
    sheet.title = "Results"
    sheet.append(headers)
    for cell in sheet[1]:
        cell.font = Font(bold=True, color="FFFFFF")
        cell.fill = PatternFill("solid", fgColor="24476B")
    for row, selected, warning in rows:
        sheet.append([row.get(header, "") for header in headers])
        row_number = sheet.max_row
        if warning:
            fill = PatternFill("solid", fgColor="FFF0C2")
        elif selected:
            fill = PatternFill("solid", fgColor="E4F3E7")
        else:
            fill = None
        if fill is not None:
            for cell in sheet[row_number]:
                cell.fill = fill
    sheet.freeze_panes = "A2"
    sheet.auto_filter.ref = sheet.dimensions
    for column_cells in sheet.columns:
        width = min(36, max(12, max(len(str(cell.value or "")) for cell in column_cells) + 2))
        sheet.column_dimensions[column_cells[0].column_letter].width = width
    workbook.save(path)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Export final CMS standings and Top K selection.")
    parser.add_argument("--contest-id", type=int, required=True, help="CMS contest id")
    parser.add_argument("--top-k", type=int, required=True, help="number of selected contestants")
    parser.add_argument("--csv-out", type=Path, default=Path("results.csv"), help="UTF-8 BOM CSV output")
    parser.add_argument("--xlsx-out", type=Path, default=Path("results.xlsx"), help="Excel workbook output")
    parser.add_argument("--no-xlsx", action="store_true", help="write only CSV")
    parser.add_argument("--include-hidden", action="store_true", help="include hidden CMS participations")
    parser.add_argument("--config", type=Path, help="CMS TOML config path")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    try:
        if args.contest_id < 1:
            raise ValueError("--contest-id must be a positive integer.")
        if args.top_k < 0:
            raise ValueError("--top-k must be zero or greater.")
        if args.config is not None:
            os.environ["CMS_CONFIG"] = str(args.config.resolve())
        tasks, records = load_rows(args.contest_id, args.include_hidden)
        headers, rows = make_output_rows(tasks, records, args.top_k)
        write_csv(args.csv_out, headers, rows)
        if not args.no_xlsx:
            write_excel(args.xlsx_out, headers, rows)
        selected_count = min(args.top_k, len(records))
        print(f"Exported {len(records)} contestant result(s); selected {selected_count} for Top K.")
        print("CSV: " + str(args.csv_out.resolve()))
        if not args.no_xlsx:
            print("Excel: " + str(args.xlsx_out.resolve()))
        return 0
    except (OSError, RuntimeError, ValueError) as error:
        print("ERROR: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
