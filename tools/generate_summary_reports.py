import argparse
import csv
import subprocess
import sys
from pathlib import Path


FORMATTED_COLUMNS = [
    "算子名称",
    "加速比",
    "fp16",
    "fp32",
    "bf16",
    "cf64",
    "int16",
    "int32",
    "int8",
    "uint8",
    "int64",
    "bool",
    "f8-e4m3fn",
    "f8-e5m2",
]

DTYPE_COLUMNS = [
    "fp16",
    "fp32",
    "bf16",
    "cf64",
    "int16",
    "int32",
    "int8",
    "uint8",
    "int64",
    "bool",
    "f8-e4m3fn",
    "f8-e5m2",
]
NOTE_COLUMNS = ["算子名称", "备注"]
PASS_RESULTS = {"pass", "passed"}


def resolve_report_tool(tools_dir: Path, tool_name: str) -> Path:
    tools_dir = tools_dir.resolve()
    tool_path = tools_dir / tool_name
    if tool_path.exists():
        return tool_path

    raise FileNotFoundError(f"Could not find {tool_name!r} under tools directory {tools_dir}")


def resolve_result_dirs(result_dir: Path) -> list[Path]:
    if (result_dir / "summary.json").is_file():
        return [result_dir]

    result_dirs = sorted(child for child in result_dir.iterdir() if (child / "summary.json").is_file())
    if result_dirs:
        return result_dirs

    raise FileNotFoundError(f"Could not find summary.json in {result_dir} or its direct subdirectories")


def ensure_output_args_are_unambiguous(args: argparse.Namespace, result_dirs: list[Path]) -> None:
    if len(result_dirs) <= 1:
        return

    custom_outputs = [
        args.output,
        args.formatted_output,
        args.notes_output,
        args.acc_err_output,
        args.perf_err_output,
        args.err_output,
        args.html_output,
    ]
    if any(custom_outputs):
        raise ValueError("Custom output paths are only supported when processing a single result directory")


def process_result_dir(result_dir: Path, args: argparse.Namespace) -> None:
    (
        default_summary_csv,
        default_formatted_csv,
        default_notes_csv,
        default_acc_err_csv,
        default_perf_err_csv,
        default_err_csv,
        default_html,
    ) = default_output_paths(result_dir)
    summary_csv = args.output or default_summary_csv
    formatted_csv = args.formatted_output or default_formatted_csv
    notes_csv = args.notes_output or default_notes_csv
    acc_err_csv = args.acc_err_output or default_acc_err_csv
    perf_err_csv = args.perf_err_output or default_perf_err_csv
    err_csv = args.err_output or default_err_csv
    html_output = args.html_output or default_html

    run_psum_text(args.tools_dir, result_dir, summary_csv)
    run_psum_html(args.tools_dir, result_dir, html_output)
    convert_summary(summary_csv, formatted_csv)
    extract_notes(summary_csv, notes_csv, include_empty=not args.only_noted)
    extract_result_errors(summary_csv, acc_err_csv, "AccRes")
    extract_result_errors(summary_csv, perf_err_csv, "PerfRes")
    extract_combined_errors(summary_csv, err_csv)

    print(f"Wrote {summary_csv}")
    print(f"Wrote {formatted_csv}")
    print(f"Wrote {notes_csv}")
    print(f"Wrote {acc_err_csv}")
    print(f"Wrote {perf_err_csv}")
    print(f"Wrote {err_csv}")
    print(f"Wrote {html_output}")


def run_psum_text(tools_dir: Path, result_dir: Path, summary_csv: Path) -> None:
    psum_text = resolve_report_tool(tools_dir, "psum_text")
    subprocess.run(
        [sys.executable, str(psum_text), "-o", str(summary_csv), str(result_dir)],
        check=True,
    )


def run_psum_html(tools_dir: Path, result_dir: Path, html_output: Path) -> None:
    psum_html = resolve_report_tool(tools_dir, "psum_html")
    subprocess.run(
        [sys.executable, str(psum_html), "-o", str(html_output), str(result_dir)],
        check=True,
    )


def parse_acc_stat(value: str) -> tuple[int, int, int]:
    parts = [part.strip() for part in value.split("/")]
    if len(parts) != 3:
        raise ValueError(f"Invalid AccStat value: {value!r}")
    passed, failed, skipped = (int(part or 0) for part in parts)
    return passed, failed, skipped


def csv_value(row: dict[str, str | None], *names: str) -> str:
    for name in names:
        value = row.get(name)
        if value is not None:
            return value.strip()
    return ""


def split_speedup_and_note(row: dict[str, str | None]) -> tuple[str, str]:
    speedup = csv_value(row, "OPAverageSpeedUp", "PerfAvg")
    note = csv_value(row, "Note")
    if note or not speedup:
        return speedup, note

    try:
        float(speedup)
    except ValueError:
        return "", speedup
    return speedup, ""


def convert_row(row: dict[str, str | None]) -> dict[str, str | int]:
    speedup, _ = split_speedup_and_note(row)

    converted: dict[str, str | int] = {
        "算子名称": csv_value(row, "ID"),
        "加速比": speedup,
    }
    for dtype in DTYPE_COLUMNS:
        converted[dtype] = csv_value(row, dtype)
    return converted


def convert_summary(input_path: Path, output_path: Path) -> None:
    with input_path.open(newline="", encoding="utf-8-sig") as src:
        reader = csv.DictReader(src)
        rows = [convert_row(row) for row in reader if csv_value(row, "ID")]

    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("w", newline="", encoding="utf-8-sig") as dst:
        writer = csv.DictWriter(dst, fieldnames=FORMATTED_COLUMNS)
        writer.writeheader()
        writer.writerows(rows)


def extract_notes(input_path: Path, output_path: Path, include_empty: bool = True) -> None:
    with input_path.open(newline="", encoding="utf-8-sig") as src:
        reader = csv.DictReader(src)
        rows = []
        for row in reader:
            op_name = csv_value(row, "ID")
            _, note = split_speedup_and_note(row)
            if not op_name or (not include_empty and not note):
                continue
            rows.append({"算子名称": op_name, "备注": note})

    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("w", newline="", encoding="utf-8-sig") as dst:
        writer = csv.DictWriter(dst, fieldnames=NOTE_COLUMNS)
        writer.writeheader()
        writer.writerows(rows)


def is_pass_result(value: str) -> bool:
    return value.strip().lower() in PASS_RESULTS


def extract_result_errors(input_path: Path, output_path: Path, result_column: str) -> None:
    with input_path.open(newline="", encoding="utf-8-sig") as src:
        reader = csv.DictReader(src)
        if reader.fieldnames is None:
            raise ValueError(f"Missing CSV header in {input_path}")
        rows = []
        for row in reader:
            if is_pass_result(csv_value(row, result_column)):
                continue
            perf_avg, note = split_speedup_and_note(row)
            row["PerfAvg"] = perf_avg
            row["Note"] = note
            rows.append(row)

    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("w", newline="", encoding="utf-8-sig") as dst:
        writer = csv.DictWriter(dst, fieldnames=reader.fieldnames)
        writer.writeheader()
        writer.writerows(rows)


def extract_combined_errors(input_path: Path, output_path: Path) -> None:
    with input_path.open(newline="", encoding="utf-8-sig") as src:
        reader = csv.DictReader(src)
        if reader.fieldnames is None:
            raise ValueError(f"Missing CSV header in {input_path}")
        rows = []
        for row in reader:
            if is_pass_result(csv_value(row, "AccRes")) and is_pass_result(csv_value(row, "PerfRes")):
                continue
            perf_avg, note = split_speedup_and_note(row)
            row["PerfAvg"] = perf_avg
            row["Note"] = note
            rows.append(row)

    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("w", newline="", encoding="utf-8-sig") as dst:
        writer = csv.DictWriter(dst, fieldnames=reader.fieldnames)
        writer.writeheader()
        writer.writerows(rows)


def default_output_paths(result_dir: Path) -> tuple[Path, Path, Path, Path, Path, Path, Path]:
    return (
        result_dir / "summary.csv",
        result_dir / "summary_formatted.csv",
        result_dir / "summary_notes.csv",
        result_dir / "summary_acc_err.csv",
        result_dir / "summary_perf_err.csv",
        result_dir / "summary_err.csv",
        result_dir / "result.html",
    )


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Generate summary reports for one result directory or all runs under a date directory."
    )
    parser.add_argument(
        "result_dir",
        type=Path,
        help="Directory containing summary.json, or a date directory containing timestamped result dirs.",
    )
    parser.add_argument(
        "--tools-dir",
        type=Path,
        default=Path(__file__).resolve().parent,
        help="Directory containing psum_text/psum_html. Defaults to this script's tools directory.",
    )
    parser.add_argument(
        "-o",
        "--output",
        type=Path,
        help="Path for raw summary CSV. Defaults to <result_dir>/summary.csv.",
    )
    parser.add_argument(
        "--formatted-output",
        type=Path,
        help="Path for formatted CSV. Defaults to <result_dir>/summary_formatted.csv.",
    )
    parser.add_argument(
        "--notes-output",
        type=Path,
        help="Path for notes CSV. Defaults to <result_dir>/summary_notes.csv.",
    )
    parser.add_argument(
        "--acc-err-output",
        type=Path,
        help="Path for AccRes error CSV. Defaults to <result_dir>/summary_acc_err.csv.",
    )
    parser.add_argument(
        "--perf-err-output",
        type=Path,
        help="Path for PerfRes error CSV. Defaults to <result_dir>/summary_perf_err.csv.",
    )
    parser.add_argument(
        "--err-output",
        type=Path,
        help="Path for combined AccRes/PerfRes error CSV. Defaults to <result_dir>/summary_err.csv.",
    )
    parser.add_argument(
        "--html-output",
        type=Path,
        help="Path for HTML report. Defaults to <result_dir>/result.html.",
    )
    parser.add_argument(
        "--only-noted",
        action="store_true",
        help="Only include operators with non-empty notes in the notes CSV.",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    result_dirs = resolve_result_dirs(args.result_dir)
    ensure_output_args_are_unambiguous(args, result_dirs)

    for result_dir in result_dirs:
        process_result_dir(result_dir, args)


if __name__ == "__main__":
    main()
