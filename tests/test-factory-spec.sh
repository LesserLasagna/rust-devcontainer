#!/usr/bin/env bash
# Validate factory/concurrency schema checks in scripts/check-factory-spec.py.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Positive check against the live repository
ok_out=$(python3 "$root/scripts/check-factory-spec.py" --root "$root")
grep -qE '^factory-spec check OK: schemaVersion 0\.1' <<<"$ok_out" || {
  printf 'FAIL: unexpected positive output: %s\n' "$ok_out" >&2
  exit 1
}

# Build a minimal valid fixture using the tracked factory/ manifest and labels
fixture="$tmp/fixture"
mkdir -p "$fixture/.github" "$fixture/template/.devcontainer" "$fixture/scripts" "$fixture/tests" "$fixture/docs"
cp -a "$root/factory" "$fixture/factory"
cp "$root/.github/labels.tsv" "$fixture/.github/labels.tsv"
# Touch files referenced by factory/ links and board.concurrency.hotspotFiles
for rel in \
  README.md \
  AGENTS.md \
  CODING_STANDARDS.md \
  scripts/run-pr-checks.sh \
  tests/test-checkers.sh \
  template/.devcontainer/compose.yaml.jinja \
  docs/reference.md; do
  mkdir -p "$fixture/$(dirname "$rel")"
  : >"$fixture/$rel"
done
mkdir -p "$fixture/.devcontainer"
: >"$fixture/.devcontainer/Dockerfile"

python3 "$root/scripts/check-factory-spec.py" --root "$fixture" >/dev/null

# Exercise every failing branch of board.maxInFlight and board.concurrency
python3 - "$root/scripts" "$fixture" <<'PY'
import importlib.util
import shutil
import sys
import tempfile
from pathlib import Path

scripts_dir = Path(sys.argv[1])
base_fixture = Path(sys.argv[2])
sys.path.insert(0, str(scripts_dir))

spec = importlib.util.spec_from_file_location(
    "check_factory_spec", scripts_dir / "check-factory-spec.py"
)
cfs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cfs)

orig_yaml = (base_fixture / "factory/factory.yaml").read_text(encoding="utf-8")


def run_case(label: str, mutate, expected_substring: str) -> None:
    with tempfile.TemporaryDirectory() as td:
        work = Path(td) / "repo"
        shutil.copytree(base_fixture, work)
        manifest = work / "factory/factory.yaml"
        manifest.write_text(mutate(orig_yaml), encoding="utf-8")
        errors = cfs.validate_factory(work)
        assert errors, f"{label}: expected validation error, got none"
        joined = "\n".join(errors)
        assert expected_substring in joined, (
            f"{label}: expected {expected_substring!r} in:\n{joined}"
        )


def run_repo_case(label: str, edit, expected_substring: str) -> None:
    with tempfile.TemporaryDirectory() as td:
        work = Path(td) / "repo"
        shutil.copytree(base_fixture, work)
        edit(work)
        errors = cfs.validate_factory(work)
        assert errors, f"{label}: expected validation error, got none"
        joined = "\n".join(errors)
        assert expected_substring in joined, (
            f"{label}: expected {expected_substring!r} in:\n{joined}"
        )


# 1. board.maxInFlight invalid values (0, negative, bool)
run_case(
    "maxInFlight zero",
    lambda t: t.replace("maxInFlight: 3", "maxInFlight: 0", 1),
    "board.maxInFlight must be a positive integer",
)
run_case(
    "maxInFlight bool",
    lambda t: t.replace("maxInFlight: 3", "maxInFlight: true", 1),
    "board.maxInFlight must be a positive integer",
)

# 2. board.concurrency non-mapping
run_case(
    "concurrency non-mapping",
    lambda t: t.replace(
        "  concurrency:\n"
        "    workspaceIsolation: isolated-worktree-or-clone\n"
        "    prChecksJobsPerAgent: 3\n"
        "    exclusiveDockerHarness: true\n"
        "    hotspotFiles:\n"
        "      - README.md\n"
        "      - scripts/run-pr-checks.sh\n"
        "      - tests/test-checkers.sh\n"
        "      - AGENTS.md\n"
        "      - template/.devcontainer/compose.yaml.jinja\n"
        "      - docs/reference.md\n",
        "  concurrency: invalid\n",
        1,
    ),
    "board.concurrency must be a mapping",
)

# 3. workspaceIsolation empty
run_case(
    "workspaceIsolation empty",
    lambda t: t.replace("workspaceIsolation: isolated-worktree-or-clone", 'workspaceIsolation: ""', 1),
    "board.concurrency.workspaceIsolation must be a non-empty string",
)

# 4. prChecksJobsPerAgent invalid (0 and bool)
run_case(
    "prChecksJobsPerAgent zero",
    lambda t: t.replace("prChecksJobsPerAgent: 3", "prChecksJobsPerAgent: 0", 1),
    "board.concurrency.prChecksJobsPerAgent must be a positive integer",
)
run_case(
    "prChecksJobsPerAgent bool",
    lambda t: t.replace("prChecksJobsPerAgent: 3", "prChecksJobsPerAgent: true", 1),
    "board.concurrency.prChecksJobsPerAgent must be a positive integer",
)

# 5. exclusiveDockerHarness non-bool
run_case(
    "exclusiveDockerHarness string",
    lambda t: t.replace("exclusiveDockerHarness: true", 'exclusiveDockerHarness: "yes"', 1),
    "board.concurrency.exclusiveDockerHarness must be a boolean",
)

# 6. hotspotFiles missing file, duplicate entry, path traversal, and absolute path
run_case(
    "hotspotFiles missing target",
    lambda t: t.replace("- docs/reference.md", "- docs/missing-hotspot.md", 1),
    "hotspotFiles entry does not exist",
)
run_case(
    "hotspotFiles duplicate entry",
    lambda t: t.replace("- docs/reference.md", "- docs/reference.md\n      - README.md", 1),
    "duplicate hotspotFiles entry",
)
run_case(
    "hotspotFiles parent traversal",
    lambda t: t.replace("- docs/reference.md", "- ../outside.md", 1),
    "must be a repo-relative file path",
)
run_case(
    "hotspotFiles absolute path",
    lambda t: t.replace("- docs/reference.md", "- /etc/passwd", 1),
    "must be a repo-relative file path",
)
run_case(
    "hotspotFiles empty",
    lambda t: t.replace(
        "    hotspotFiles:\n"
        "      - README.md\n"
        "      - scripts/run-pr-checks.sh\n"
        "      - tests/test-checkers.sh\n"
        "      - AGENTS.md\n"
        "      - template/.devcontainer/compose.yaml.jinja\n"
        "      - docs/reference.md\n",
        "    hotspotFiles: none\n",
        1,
    ),
    "board.concurrency.hotspotFiles must be a non-empty list",
)

# 7. Required concurrency subkeys: deleting any single one must fail
CONCURRENCY_BLOCKS = {
    "workspaceIsolation": "    workspaceIsolation: isolated-worktree-or-clone\n",
    "prChecksJobsPerAgent": "    prChecksJobsPerAgent: 3\n",
    "exclusiveDockerHarness": "    exclusiveDockerHarness: true\n",
    "hotspotFiles": (
        "    hotspotFiles:\n"
        "      - README.md\n"
        "      - scripts/run-pr-checks.sh\n"
        "      - tests/test-checkers.sh\n"
        "      - AGENTS.md\n"
        "      - template/.devcontainer/compose.yaml.jinja\n"
        "      - docs/reference.md\n"
    ),
}
for req_key, block_text in CONCURRENCY_BLOCKS.items():
    run_repo_case(
        f"concurrency missing {req_key}",
        lambda w, b=block_text: (w / "factory/factory.yaml").write_text(
            (w / "factory/factory.yaml").read_text(encoding="utf-8").replace(b, "", 1),
            encoding="utf-8",
        ),
        f"missing required key '{req_key}'",
    )

# 8. Dropping the whole concurrency contract while maxInFlight > 1 must fail
run_repo_case(
    "concurrency contract removed under maxInFlight > 1",
    lambda w: (w / "factory/factory.yaml").write_text(
        (w / "factory/factory.yaml").read_text(encoding="utf-8").replace(
            "  concurrency:\n"
            "    workspaceIsolation: isolated-worktree-or-clone\n"
            "    prChecksJobsPerAgent: 3\n"
            "    exclusiveDockerHarness: true\n"
            "    hotspotFiles:\n"
            "      - README.md\n"
            "      - scripts/run-pr-checks.sh\n"
            "      - tests/test-checkers.sh\n"
            "      - AGENTS.md\n"
            "      - template/.devcontainer/compose.yaml.jinja\n"
            "      - docs/reference.md\n",
            "",
            1,
        ),
        encoding="utf-8",
    ),
    "board.maxInFlight > 1 requires a board.concurrency contract",
)

# 9. Hotspot drift: an entry missing from the prose contracts must fail
for doc_rel in ("factory/workers/foreman/worker.md", "factory/README.md"):
    run_repo_case(
        f"hotspot drift in {doc_rel}",
        lambda w, d=doc_rel: (w / d).write_text(
            (w / d).read_text(encoding="utf-8").replace(
                "`tests/test-checkers.sh`", "`REMOVED-HOTSPOT`"
            ),
            encoding="utf-8",
        ),
        f"is not documented in {doc_rel}",
    )
PY

printf 'PASS: factory-spec concurrency and hotspot file-ownership validation verified\n'
