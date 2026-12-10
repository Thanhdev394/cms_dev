#!/usr/bin/env python3
"""Convert a Themis task directory to the CMS Italian YAML task format."""

from __future__ import annotations

import argparse
import json
import math
from pathlib import Path
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass


@dataclass(frozen=True)
class TestPair:
    input_path: Path
    output_path: Path
    relative_path: Path
    group: str | None


def natural_key(value: str) -> tuple[tuple[int, object], ...]:
    parts = re.split(r"(\d+)", value.casefold())
    return tuple((0, int(part)) if part.isdigit() else (1, part) for part in parts)


def safe_yaml_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def valid_cms_name(value: str, label: str) -> str:
    if not re.fullmatch(r"[A-Za-z0-9_-]+", value):
        raise ValueError(f"{label} must contain only ASCII letters, digits, '_' or '-'.")
    return value


def find_test_pairs(source: Path) -> list[TestPair]:
    input_files: dict[tuple[Path, str], Path] = {}
    output_files: dict[tuple[Path, str], Path] = {}
    duplicates: list[str] = []

    for path in source.rglob("*"):
        if not path.is_file():
            continue
        extension = path.suffix.casefold()
        if extension not in {".inp", ".out"}:
            continue
        key = (path.parent, path.stem.casefold())
        target = input_files if extension == ".inp" else output_files
        if key in target:
            duplicates.append(str(path))
        target[key] = path

    if duplicates:
        raise ValueError("Duplicate input/output files found: " + ", ".join(duplicates))
    missing_output = sorted(set(input_files) - set(output_files), key=lambda key: natural_key(str(key[0] / key[1])))
    missing_input = sorted(set(output_files) - set(input_files), key=lambda key: natural_key(str(key[0] / key[1])))
    if missing_output or missing_input:
        detail = []
        if missing_output:
            detail.append("missing OUT for " + ", ".join(str(input_files[key]) for key in missing_output))
        if missing_input:
            detail.append("missing INP for " + ", ".join(str(output_files[key]) for key in missing_input))
        raise ValueError("Every testcase must have a matching INP and OUT file: " + "; ".join(detail))

    pairs: list[TestPair] = []
    for key in input_files:
        input_path = input_files[key]
        output_path = output_files[key]
        relative_parent = input_path.parent.relative_to(source)
        components = list(relative_parent.parts)
        group: str | None = None
        if source.name.casefold().startswith("sub"):
            group = source.name
        else:
            for index, component in enumerate(components):
                if component.casefold().startswith("sub"):
                    group = Path(*components[:index + 1]).as_posix()
                    break
        relative_path = input_path.relative_to(source)
        pairs.append(TestPair(input_path, output_path, relative_path, group))

    pairs.sort(key=lambda pair: natural_key(pair.relative_path.as_posix()))
    if not pairs:
        raise ValueError("No matching .INP/.OUT testcase pairs were found.")

    return pairs


def allocate_weights(group_count: int, raw_weights: str | None) -> list[int]:
    if group_count < 1:
        raise ValueError("At least one subtask group is required.")
    if group_count > 100:
        raise ValueError("CMS GroupMin needs positive integer points; at most 100 groups are supported.")
    if raw_weights is None:
        base, remainder = divmod(100, group_count)
        return [base + (1 if index < remainder else 0) for index in range(group_count)]
    try:
        weights = [int(item.strip()) for item in raw_weights.split(",")]
    except ValueError as error:
        raise ValueError("--weights must be comma-separated integers.") from error
    if len(weights) != group_count:
        raise ValueError(f"--weights requires exactly {group_count} values for these subtasks.")
    if any(weight <= 0 for weight in weights) or sum(weights) != 100:
        raise ValueError("Subtask weights must be positive integers and sum to 100.")
    return weights


def find_optional_pdf(source: Path, file_stem: str) -> Path | None:
    pdfs = sorted(
        (path for path in source.rglob("*") if path.is_file() and path.suffix.casefold() == ".pdf"),
        key=lambda path: natural_key(path.relative_to(source).as_posix()),
    )
    preferred = [path for path in pdfs if path.stem.casefold() == file_stem.casefold()]
    if preferred:
        return preferred[0]
    if len(pdfs) == 1:
        return pdfs[0]
    if len(pdfs) > 1:
        raise ValueError("More than one statement PDF was found; keep one PDF or name it after the task.")
    return None


def find_checker(source: Path, selected: Path | None) -> Path | None:
    if selected is not None:
        checker = selected if selected.is_absolute() else source / selected
        if not checker.is_file():
            raise ValueError("Checker source does not exist: " + str(checker))
        return checker
    checkers = sorted(
        (path for path in source.rglob("*") if path.is_file() and path.name.casefold() == "checker.cpp"),
        key=lambda path: natural_key(path.relative_to(source).as_posix()),
    )
    if len(checkers) > 1:
        raise ValueError("More than one checker.cpp was found; select one with --checker.")
    return checkers[0] if checkers else None


def write_task_yaml(
    task_dir: Path,
    task_name: str,
    title: str,
    file_stem: str,
    count: int,
    grouped: list[tuple[str, list[TestPair], int]] | None,
    time_limit: float,
    memory_limit: int,
    primary_language: str,
) -> None:
    lines = [
        f"name: {safe_yaml_string(task_name)}",
        f"title: {safe_yaml_string(title)}",
        f"n_input: {count}",
        f"time_limit: {time_limit}",
        f"memory_limit: {memory_limit}",
        f"infile: {safe_yaml_string(file_stem + '.INP')}",
        f"outfile: {safe_yaml_string(file_stem + '.OUT')}",
        f"primary_language: {safe_yaml_string(primary_language)}",
        "score_precision: 2",
    ]
    if grouped is None:
        lines.append("total_value: 100.0")
    else:
        lines.extend([
            "score_type: GroupMin",
            "score_type_parameters:",
        ])
        for _, cases, weight in grouped:
            lines.append(f"  - [{weight}, {len(cases)}]")
        gen_dir = task_dir / "gen"
        gen_dir.mkdir(parents=True, exist_ok=True)
        gen_lines: list[str] = []
        case_number = 0
        for _, cases, weight in grouped:
            gen_lines.append(f"# ST: {weight}")
            for _ in cases:
                gen_lines.append(f"case_{case_number}")
                case_number += 1
        (gen_dir / "GEN").write_text("\n".join(gen_lines) + "\n", encoding="utf-8")
    (task_dir / "task.yaml").write_text("\n".join(lines) + "\n", encoding="utf-8")


def prepare_output_dir(output_dir: Path, source: Path, force: bool) -> None:
    output_dir = output_dir.resolve()
    source = source.resolve()
    if output_dir == source or source.is_relative_to(output_dir) or output_dir.is_relative_to(source):
        raise ValueError("The output directory must be separate from the Themis source directory.")
    if output_dir.exists():
        if not output_dir.is_dir():
            raise ValueError("Output path exists and is not a directory: " + str(output_dir))
        if any(output_dir.iterdir()):
            if not force:
                raise ValueError("Output directory is not empty; pass --force to replace it.")
            shutil.rmtree(output_dir)
    output_dir.mkdir(parents=True, exist_ok=True)


def import_task(task_dir: Path, contest_id: int, has_statement: bool, command: str | None) -> None:
    importer = command or shutil.which("cmsImportTask")
    if importer is None:
        raise FileNotFoundError("cmsImportTask is not on PATH; activate the CMS virtualenv or use --no-import.")
    args = [importer, "--loader", "italy_yaml", "--contest-id", str(contest_id)]
    if not has_statement:
        args.append("--no-statement")
    args.append(str(task_dir))
    subprocess.run(args, check=True)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Convert Themis testcase folders into a CMS importable task."
    )
    parser.add_argument("source", type=Path, help="Themis problem directory")
    parser.add_argument("--output", type=Path, help="output CMS task directory")
    parser.add_argument("--contest-id", type=int, help="CMS contest id to attach the task to")
    parser.add_argument("--task-name", help="CMS task codename; defaults to the input basename")
    parser.add_argument("--title", help="task title; defaults to the task codename")
    parser.add_argument("--file-stem", help="freopen basename; defaults to the Themis input basename")
    parser.add_argument("--weights", help="comma-separated integer subtask scores totaling 100")
    parser.add_argument("--checker", type=Path, help="checker.cpp path, relative to source or absolute")
    parser.add_argument("--checker-compiler", default="g++", help="C++ compiler used for checker.cpp")
    parser.add_argument("--time-limit", type=float, default=2.0)
    parser.add_argument("--memory-limit", type=int, default=512, help="memory limit in MiB")
    parser.add_argument("--primary-language", default="en", help="CMS statement language code")
    parser.add_argument("--cms-import-task", help="cmsImportTask executable path")
    parser.add_argument("--no-import", action="store_true", help="only write the CMS task folder")
    parser.add_argument("--force", action="store_true", help="replace a non-empty output directory")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    try:
        source = args.source.resolve()
        if not source.is_dir():
            raise ValueError("Themis source must be a directory: " + str(source))
        if not args.no_import and (args.contest_id is None or args.contest_id < 1):
            raise ValueError("--contest-id must be a positive integer unless --no-import is used.")
        if not math.isfinite(args.time_limit) or args.time_limit <= 0 or args.memory_limit <= 0:
            raise ValueError("Time and memory limits must be finite and positive.")
        pairs = find_test_pairs(source)
        inferred_name = re.sub(r"[^A-Za-z0-9_-]+", "_", source.name).strip("_-")
        if not args.task_name and not inferred_name:
            raise ValueError("The source folder name cannot be used as a CMS task name; pass --task-name.")
        task_name = valid_cms_name(args.task_name or inferred_name, "task name")
        file_stem = valid_cms_name((args.file_stem or task_name).upper(), "file stem")
        title = args.title or task_name

        groups_found = sorted({pair.group for pair in pairs if pair.group is not None}, key=natural_key)
        has_subtasks = bool(groups_found)
        grouped: list[tuple[str, list[TestPair], int]] | None = None
        if has_subtasks:
            grouped_cases: dict[str, list[TestPair]] = {name: [] for name in groups_found}
            if any(pair.group is None for pair in pairs):
                grouped_cases["Ungrouped"] = []
            for pair in pairs:
                grouped_cases[pair.group or "Ungrouped"].append(pair)
            group_names = sorted(grouped_cases, key=natural_key)
            weights = allocate_weights(len(group_names), args.weights)
            grouped = [
                (name, grouped_cases[name], weights[index])
                for index, name in enumerate(group_names)
            ]
        elif args.weights is not None:
            raise ValueError("--weights is only valid when the source contains Sub* subtask directories.")

        output_dir = args.output or source.parent / (task_name + "-cms")
        prepare_output_dir(output_dir, source, args.force)
        input_dir = output_dir / "input"
        output_test_dir = output_dir / "output"
        input_dir.mkdir(parents=True)
        output_test_dir.mkdir(parents=True)
        for index, pair in enumerate(pairs):
            shutil.copyfile(pair.input_path, input_dir / f"input{index}.txt")
            shutil.copyfile(pair.output_path, output_test_dir / f"output{index}.txt")

        pdf_path = find_optional_pdf(source, file_stem)
        if pdf_path is not None:
            statement_dir = output_dir / "statement"
            statement_dir.mkdir()
            shutil.copyfile(pdf_path, statement_dir / "statement.pdf")

        checker_source = find_checker(source, args.checker)
        if checker_source is not None:
            check_dir = output_dir / "check"
            check_dir.mkdir()
            local_checker_source = check_dir / "checker.cpp"
            shutil.copyfile(checker_source, local_checker_source)
            checker_binary = check_dir / "checker"
            compiler = shutil.which(args.checker_compiler)
            if compiler is None:
                raise FileNotFoundError("C++ checker compiler not found: " + args.checker_compiler)
            subprocess.run(
                [compiler, "-std=c++17", "-O2", "-static", "-I", str(checker_source.parent),
                 str(local_checker_source), "-o", str(checker_binary)],
                check=True,
                cwd=check_dir,
            )
            checker_binary.chmod(0o755)

        write_task_yaml(
            output_dir,
            task_name,
            title,
            file_stem,
            len(pairs),
            grouped,
            args.time_limit,
            args.memory_limit,
            args.primary_language,
        )

        if not args.no_import:
            import_task(output_dir, args.contest_id, pdf_path is not None, args.cms_import_task)
        print(f"Created CMS task {task_name} with {len(pairs)} testcase(s) at {output_dir}.")
        if has_subtasks:
            print(f"Created GroupMin configuration for {len(grouped or [])} subtask group(s).")
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print("ERROR: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
