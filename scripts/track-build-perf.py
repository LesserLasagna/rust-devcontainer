"""Execute a build or check command, track its duration, and enforce a time budget."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
import time


DEFAULT_REPORT_PATH = ".reports/build-perf.json"
SUMMARY_HEADER = "## Build & Check Performance"


def positive_float(raw):
    try:
        value = float(raw)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"invalid float: {raw!r}") from exc
    if value <= 0:
        raise argparse.ArgumentTypeError("value must be greater than 0")
    return value


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Measure a build/check command against a wall-clock budget.",
    )
    parser.add_argument("--name", required=True, help="Logical step or job name.")
    parser.add_argument(
        "--budget-seconds",
        type=positive_float,
        required=True,
        help="Maximum allowed wall-clock duration in seconds.",
    )
    parser.add_argument(
        "--report",
        type=Path,
        default=None,
        help=f"JSON report path (default: $RDC_PERF_REPORT or {DEFAULT_REPORT_PATH}).",
    )
    parser.add_argument(
        "--prom-out",
        type=Path,
        default=None,
        help="Optional Prometheus/OpenMetrics output file path.",
    )
    parser.add_argument(
        "command",
        nargs=argparse.REMAINDER,
        help="Command to execute (optionally preceded by --).",
    )
    args = parser.parse_args(argv)
    cmd = list(args.command)
    if cmd and cmd[0] == "--":
        cmd = cmd[1:]
    if not cmd:
        parser.error("missing command to execute")
    args.command = cmd
    return args


def append_json_record(report_path, record):
    records = []
    if report_path.is_file():
        existing = json.loads(report_path.read_text(encoding="utf-8"))
        if isinstance(existing, list):
            records = existing
        else:
            raise ValueError(f"expected JSON array in {report_path}")
    records.append(record)
    report_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.write_text(json.dumps(records, indent=2) + "\n", encoding="utf-8", newline="\n")


def write_prometheus_metrics(prom_path, record):
    step = record["name"].replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
    within = 1 if record["within_budget"] else 0
    lines = [
        "# HELP rdc_build_step_duration_seconds Wall-clock duration of build/check step in seconds.",
        "# TYPE rdc_build_step_duration_seconds gauge",
        f'rdc_build_step_duration_seconds{{step="{step}"}} {record["duration_seconds"]}',
        "# HELP rdc_build_step_exit_code Exit code of build/check step.",
        "# TYPE rdc_build_step_exit_code gauge",
        f'rdc_build_step_exit_code{{step="{step}"}} {record["exit_code"]}',
        "# HELP rdc_build_step_within_budget Whether build/check step stayed within its time budget (1=yes, 0=no).",
        "# TYPE rdc_build_step_within_budget gauge",
        f'rdc_build_step_within_budget{{step="{step}"}} {within}',
    ]
    prom_path.parent.mkdir(parents=True, exist_ok=True)
    prom_path.write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")


def append_step_summary(record):
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    target = Path(summary_path)
    existing = target.read_text(encoding="utf-8") if target.is_file() else ""
    status = "PASS" if (record["exit_code"] == 0 and record["within_budget"]) else "FAIL"
    lines = []
    if SUMMARY_HEADER not in existing:
        if existing and not existing.endswith("\n"):
            lines.append("")
        lines.extend(
            [
                SUMMARY_HEADER,
                "",
                "| Step | Duration (s) | Budget (s) | Exit | Status |",
                "| --- | ---: | ---: | ---: | --- |",
            ]
        )
    lines.append(
        f"| `{record['name']}` | {record['duration_seconds']:.2f} | "
        f"{record['budget_seconds']:.2f} | {record['exit_code']} | {status} |"
    )
    with target.open("a", encoding="utf-8", newline="\n") as handle:
        handle.write("\n".join(lines) + "\n")


def main(argv=None):
    args = parse_args(argv)
    report_raw = str(args.report) if args.report else os.environ.get("RDC_PERF_REPORT", DEFAULT_REPORT_PATH)
    report_path = Path(report_raw)

    started = time.monotonic()
    proc = subprocess.run(args.command, check=False)
    duration = round(time.monotonic() - started, 3)

    within_budget = duration <= args.budget_seconds
    record = {
        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "name": args.name,
        "command": args.command,
        "duration_seconds": duration,
        "budget_seconds": args.budget_seconds,
        "within_budget": within_budget,
        "exit_code": proc.returncode,
    }
    append_json_record(report_path, record)
    if args.prom_out:
        write_prometheus_metrics(args.prom_out, record)
    append_step_summary(record)

    if proc.returncode != 0:
        print(
            f"build-perf: {args.name} failed (exit {proc.returncode}) in {duration:.2f}s "
            f"(budget {args.budget_seconds:.2f}s)",
            file=sys.stderr,
        )
        return proc.returncode

    if not within_budget:
        print(
            f"build-perf: {args.name} exceeded budget ({duration:.2f}s > {args.budget_seconds:.2f}s)",
            file=sys.stderr,
        )
        return 1

    print(
        f"build-perf: {args.name} OK in {duration:.2f}s (budget {args.budget_seconds:.2f}s)"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(f"track-build-perf: {error}", file=sys.stderr)
        sys.exit(1)
