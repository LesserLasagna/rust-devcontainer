#!/usr/bin/env bash
# Offline unit tests for .github/labels.tsv, scripts/audit-labels,
# scripts/sync-labels, and canonical label references across the repository.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/rdc-labels-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

expect_pass() {
  local label=$1
  shift
  if ! "$@" >/dev/null 2>"$tmp/stderr"; then
    printf 'FAIL [%s]: expected exit 0, got failure:\n%s\n' "$label" "$(cat "$tmp/stderr")" >&2
    exit 1
  fi
}

expect_fail() {
  local label=$1
  local pattern=$2
  shift 2
  if "$@" >/dev/null 2>"$tmp/stderr"; then
    printf 'FAIL [%s]: expected non-zero exit, got 0\n' "$label" >&2
    exit 1
  fi
  if ! grep -Fq -- "$pattern" "$tmp/stderr"; then
    printf "FAIL [%s]: stderr missing '%s':\n%s\n" "$label" "$pattern" "$(cat "$tmp/stderr")" >&2
    exit 1
  fi
}

# 1. Validate the repository's real catalog.
expect_pass "repo catalog" scripts/audit-labels --check-catalog

# 2. Catalog negative cases.
base_catalog() {
  cat <<'EOF'
P0	b60205	Priority 0
P1	d93f0b	Priority 1
P2	fbca04	Priority 2
P3	c2e0c6	Priority 3
needs-triage	e4e669	Needs triage
type: bug	d73a4a	Bug
area: ci	1d76db	CI
EOF
}

{ base_catalog; printf 'p0\tb60205\tDuplicate case-insensitive\n'; } > "$tmp/dup.tsv"
expect_fail "duplicate catalog name" "duplicate label" \
  scripts/audit-labels --labels-file "$tmp/dup.tsv" --check-catalog

{ base_catalog; printf 'type: chore\t#ededed\tBad color\n'; } > "$tmp/color.tsv"
expect_fail "invalid hex color" "6-digit hex code" \
  scripts/audit-labels --labels-file "$tmp/color.tsv" --check-catalog

long_desc=$(printf 'x%.0s' {1..101})
{ base_catalog; printf 'type: chore\tededed\t%s\n' "$long_desc"; } > "$tmp/long.tsv"
expect_fail "overlong description" "exceeds 100 characters" \
  scripts/audit-labels --labels-file "$tmp/long.tsv" --check-catalog

{ base_catalog; printf 'bad-columns-only-two\t1d76db\n'; } > "$tmp/cols.tsv"
expect_fail "wrong column count" "expected 3 tab-separated columns" \
  scripts/audit-labels --labels-file "$tmp/cols.tsv" --check-catalog

# 3. Positive issue audits (single and batch offline JSON).
expect_pass "valid P2 issue" \
  scripts/audit-labels --labels-json '["type: feature", "area: ci", "P2"]'

expect_pass "valid untriaged bug template issue without area:*" \
  scripts/audit-labels --labels-json '["type: bug", "needs-triage"]'

expect_pass "valid untriaged feature template issue without area:*" \
  scripts/audit-labels --labels-json '["type: feature", "needs-triage"]'

expect_pass "valid needs-triage multi-area pipeline issue" \
  scripts/audit-labels --labels-json '{"number":42,"labels":[{"name":"type: bug"},{"name":"area: image"},{"name":"area: lsp"},{"name":"needs-triage"},{"name":"feature-pipeline"},{"name":"stage:implement"},{"name":"breaking"}]}'

# 4. Negative issue audits.
expect_fail "missing type:*" "missing required 'type: *' label" \
  scripts/audit-labels --labels-json '["area: ci", "P2"]'

expect_fail "untriaged missing type:*" "missing required 'type: *' label" \
  scripts/audit-labels --labels-json '["needs-triage"]'

expect_fail "duplicate type:*" "duplicate 'type: *' labels" \
  scripts/audit-labels --labels-json '["type: bug", "type: chore", "area: ci", "P1"]'

expect_fail "triaged missing area:*" "missing required 'area: *' label" \
  scripts/audit-labels --labels-json '["type: bug", "P2"]'

expect_fail "needs-triage with priority still requires area:*" "missing required 'area: *' label" \
  scripts/audit-labels --labels-json '["type: bug", "needs-triage", "P2"]'

expect_fail "untriaged with unknown label" "unknown label(s) not in catalog" \
  scripts/audit-labels --labels-json '["type: bug", "needs-triage", "nonexistent-label"]'

expect_fail "missing priority or triage" "missing priority (P0-P3) or 'needs-triage'" \
  scripts/audit-labels --labels-json '["type: chore", "area: docs"]'

expect_fail "duplicate priorities" "conflicting priority labels" \
  scripts/audit-labels --labels-json '["type: bug", "area: image", "P0", "P1"]'

expect_fail "conflicting P1 + needs-triage" "conflicting priority and triage labels" \
  scripts/audit-labels --labels-json '["type: feature", "area: template", "P1", "needs-triage"]'

expect_fail "conflicting stage:*" "conflicting 'stage:*' labels" \
  scripts/audit-labels --labels-json '["type: feature", "area: factory", "P2", "stage:triage", "stage:spec"]'

expect_fail "unknown label" "unknown label(s) not in catalog" \
  scripts/audit-labels --labels-json '["type: feature", "area: ci", "P2", "enhancement"]'

cat > "$tmp/issues.json" <<'EOF'
[
  {"number": 101, "labels": [{"name": "type: chore"}, {"name": "area: ci"}, {"name": "P2"}]},
  {"number": 102, "labels": [{"name": "area: docs"}, {"name": "needs-triage"}]},
  {"number": 103, "labels": [{"name": "type: bug"}, {"name": "P1"}, {"name": "needs-triage"}]}
]
EOF
expect_fail "batch audit reports all violations" "2 of 3 issue(s)" \
  scripts/audit-labels --labels-json "@$tmp/issues.json"
grep -Fq 'issue #102:' "$tmp/stderr"
grep -Fq 'issue #103:' "$tmp/stderr"

# 5. Offline sync-labels tests with a stubbed gh binary.
cat > "$tmp/fake-gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${FAKE_GH_LOG}"
if [[ "${1:-}" == "label" && "${2:-}" == "list" ]]; then
  cat "${FAKE_GH_LABELS_JSON}"
  exit 0
fi
exit 0
EOF
chmod 0755 "$tmp/fake-gh"

cat > "$tmp/min.tsv" <<'EOF'
P0	b60205	Priority 0
P1	d93f0b	Priority 1
P2	fbca04	Priority 2
P3	c2e0c6	Priority 3
needs-triage	e4e669	Needs triage
type: bug	d73a4a	Bug
area: ci	1d76db	CI
EOF

cat > "$tmp/remote-in-sync.json" <<'EOF'
[
  {"name":"P0","color":"B60205","description":"Priority 0"},
  {"name":"P1","color":"d93f0b","description":"Priority 1"},
  {"name":"P2","color":"fbca04","description":"Priority 2"},
  {"name":"P3","color":"c2e0c6","description":"Priority 3"},
  {"name":"needs-triage","color":"e4e669","description":"Needs triage"},
  {"name":"type: bug","color":"d73a4a","description":"Bug"},
  {"name":"area: ci","color":"1d76db","description":"CI"}
]
EOF
: > "$tmp/gh.log"
out=$(GH_BIN="$tmp/fake-gh" FAKE_GH_LOG="$tmp/gh.log" FAKE_GH_LABELS_JSON="$tmp/remote-in-sync.json" \
  scripts/sync-labels --labels-file "$tmp/min.tsv" --dry-run)
grep -Fq '0 created, 0 updated, 7 unchanged, 0 unmanaged (dry-run)' <<<"$out"

cat > "$tmp/remote-drift.json" <<'EOF'
[
  {"name":"P0","color":"000000","description":"Old desc"},
  {"name":"P1","color":"d93f0b","description":"Priority 1"},
  {"name":"P2","color":"fbca04","description":"Priority 2"},
  {"name":"P3","color":"c2e0c6","description":"Priority 3"},
  {"name":"needs-triage","color":"e4e669","description":"Needs triage"},
  {"name":"type: bug","color":"d73a4a","description":"Bug"},
  {"name":"legacy-extra","color":"ffffff","description":"Unmanaged"}
]
EOF
: > "$tmp/gh.log"
out=$(GH_BIN="$tmp/fake-gh" FAKE_GH_LOG="$tmp/gh.log" FAKE_GH_LABELS_JSON="$tmp/remote-drift.json" \
  scripts/sync-labels --labels-file "$tmp/min.tsv" --dry-run)
grep -Fq '1 created, 1 updated, 5 unchanged, 1 unmanaged (dry-run)' <<<"$out"
if grep -Fq 'label create' "$tmp/gh.log"; then
  printf 'FAIL [sync dry-run]: unexpectedly invoked gh label create\n' >&2
  exit 1
fi

: > "$tmp/gh.log"
out=$(GH_BIN="$tmp/fake-gh" FAKE_GH_LOG="$tmp/gh.log" FAKE_GH_LABELS_JSON="$tmp/remote-drift.json" \
  scripts/sync-labels --labels-file "$tmp/min.tsv" --prune --repo owner/repo)
grep -Fq '1 created, 1 updated, 5 unchanged, 1 unmanaged, 1 pruned' <<<"$out"
grep -Fq 'label create area: ci --color 1d76db --description CI --repo owner/repo' "$tmp/gh.log"
grep -Fq 'label create P0 --color b60205 --description Priority 0 --force --repo owner/repo' "$tmp/gh.log"
grep -Fq 'label delete legacy-extra --yes --repo owner/repo' "$tmp/gh.log"

# 6. Verify repository issue templates, release.yml, Dependabot, canonical-board skill, and alert script use canonical labels.
python3 - <<'PY'
import importlib.machinery
import importlib.util
from pathlib import Path
import re
import sys

root = Path.cwd()
sys.path.insert(0, str(root / "scripts"))
from _labels import load_catalog  # noqa: E402

audit_loader = importlib.machinery.SourceFileLoader("audit_labels", str(root / "scripts" / "audit-labels"))
audit_spec = importlib.util.spec_from_loader(audit_loader.name, audit_loader)
audit_mod = importlib.util.module_from_spec(audit_spec)
audit_loader.exec_module(audit_mod)

catalog = {spec.name for spec in load_catalog(root / ".github" / "labels.tsv")}

assert audit_mod.triage_conflict_removals(["type: bug", "area: ci", "needs-triage", "P2"], catalog) == ["needs-triage"]
assert audit_mod.triage_conflict_removals(["type: bug", "needs-triage"], catalog) == []
assert audit_mod.triage_conflict_removals(["type: bug", "area: ci", "needs-triage", "P0", "P1"], catalog) == []
assert audit_mod.triage_conflict_removals(["type: bug", "area: ci", "P2"], catalog) == []

for tmpl in sorted((root / ".github" / "ISSUE_TEMPLATE").glob("*.yml")):
    if tmpl.name == "config.yml":
        continue
    text = tmpl.read_text(encoding="utf-8")
    match = re.search(r"^labels:\s*\[([^\]]*)\]", text, re.M)
    assert match, f"{tmpl}: missing top-level labels list"
    labels = [item.strip().strip("\"'") for item in match.group(1).split(",") if item.strip()]
    unknown = [name for name in labels if name not in catalog]
    assert not unknown, f"{tmpl}: non-canonical labels: {unknown}"
    violations = audit_mod.audit_issue_labels(labels, catalog)
    assert not violations, f"{tmpl}: template labels fail audit-labels: {violations}"

config_text = (root / ".github" / "ISSUE_TEMPLATE" / "config.yml").read_text(encoding="utf-8")
assert "contact_links:" in config_text, ".github/ISSUE_TEMPLATE/config.yml: missing contact_links"
assert "https://github.com/LesserLasagna/rust-devcontainer/security/advisories/new" in config_text, (
    ".github/ISSUE_TEMPLATE/config.yml: missing private security advisory URL"
)
assert "SECURITY.md" in config_text, ".github/ISSUE_TEMPLATE/config.yml: missing SECURITY.md reference"

release_text = (root / ".github" / "release.yml").read_text(encoding="utf-8")
release_labels = []
for block in re.finditer(r"^([ ]*)labels:\n((?:\1[ ]+-\s+.+(?:\n|$))+)", release_text, re.M):
    for line in block.group(2).splitlines():
        lbl = line.strip().lstrip("-").strip().strip("\"'")
        if lbl and lbl != "*":
            release_labels.append(lbl)
assert len(release_labels) >= 8, f".github/release.yml: expected category/exclude labels, got {release_labels}"
unknown_rel = [name for name in release_labels if name not in catalog]
assert not unknown_rel, f".github/release.yml: non-canonical labels: {unknown_rel}"

# Verify pr-review.yml stale type:*/breaking removal keys off previous Conventional Commit title
pr_review_text = (root / ".github" / "workflows" / "pr-review.yml").read_text(encoding="utf-8")
snippet_match = re.search(r"python3 -c '\n(.*?)\n[ ]*'\)", pr_review_text, re.S)
assert snippet_match, ".github/workflows/pr-review.yml: missing stale-label pruning python snippet"
snippet = "\n".join(line[10:] if line.startswith(" " * 10) else line for line in snippet_match.group(1).splitlines())

import os, subprocess

def run_pr_review_prune(current, inferred, previous_title=""):
    env = dict(os.environ)
    env["CURRENT_JSON"] = __import__("json").dumps(current)
    env["INFERRED_JSON"] = __import__("json").dumps(inferred)
    env["PREVIOUS_TITLE"] = previous_title
    proc = subprocess.run([sys.executable, "-c", snippet], env=env, capture_output=True, text=True, check=True)
    return [line for line in proc.stdout.splitlines() if line]

# Title edited from feat!: ... to non-conventional title -> drops both type: feature and breaking
assert run_pr_review_prune(
    ["type: feature", "breaking", "area: ci"],
    [],
    "feat!: drop legacy key",
) == ["type%3A%20feature", "breaking"]
# Title edited from feat: ... to fix: ... -> drops stale type: feature
assert run_pr_review_prune(
    ["type: feature", "area: ci"],
    ["type: bug"],
    "feat: add check",
) == ["type%3A%20feature"]
# Non-conventional title edited to another non-conventional title -> preserves hand-applied type:* and breaking
assert run_pr_review_prune(
    ["type: bug", "breaking", "area: ci"],
    [],
    "Fix crash",
) == []
# Non-conventional title edited to conventional title -> replaces hand-applied type:* with inferred type:*
assert run_pr_review_prune(
    ["type: bug", "area: ci"],
    ["type: feature"],
    "Fix crash",
) == ["type%3A%20bug"]
# Non-edit event with new derived type: bug clears pre-existing stale type: feature
assert run_pr_review_prune(
    ["type: feature", "area: ci"],
    ["type: bug", "area: ci"],
    "",
) == ["type%3A%20feature"]
# Non-edit event without derived type preserves manual type label
assert run_pr_review_prune(
    ["type: bug", "area: ci"],
    ["area: ci"],
    "",
) == []

board_skill = (root / ".factory" / "skills" / "canonical-board" / "SKILL.md").read_text(encoding="utf-8")
for stale in ("status: in-progress", "`refactor`", "`test`", "`perf`"):
    assert stale not in board_skill, f"canonical-board/SKILL.md still references non-canonical {stale}"

# Verify bootstrap-project-board Issue Type options stay aligned with canonical type:* labels
boot_loader = importlib.machinery.SourceFileLoader(
    "bootstrap_project_board", str(root / "scripts" / "bootstrap-project-board")
)
boot_spec = importlib.util.spec_from_loader(boot_loader.name, boot_loader)
boot_mod = importlib.util.module_from_spec(boot_spec)
boot_loader.exec_module(boot_mod)
catalog_types = {name.split(":", 1)[1].strip() for name in catalog if name.startswith("type: ")}
assert set(boot_mod.CANONICAL_ISSUE_TYPE_OPTIONS) == catalog_types, (
    f"bootstrap-project-board Issue Type drift: {boot_mod.CANONICAL_ISSUE_TYPE_OPTIONS} != {sorted(catalog_types)}"
)

dep_text = (root / ".github" / "dependabot.yml").read_text(encoding="utf-8")
dep_block = re.search(r"^\s*labels:\n((?:\s+-\s+.+\n)+)", dep_text, re.M)
assert dep_block, ".github/dependabot.yml: missing labels block"
dep_labels = [
    line.strip().lstrip("-").strip().strip("\"'")
    for line in dep_block.group(1).splitlines()
]
unknown_dep = [name for name in dep_labels if name not in catalog]
assert not unknown_dep, f".github/dependabot.yml: non-canonical labels: {unknown_dep}"

spec = importlib.util.spec_from_file_location(
    "manage_alert_issue", root / "scripts" / "manage-alert-issue.py"
)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
for component in ("kit", "image", "release"):
    alert_labels = mod.labels_for_component(component)
    unknown_alert = [name for name in alert_labels if name not in catalog]
    assert not unknown_alert, f"manage-alert-issue ({component}): non-canonical labels: {unknown_alert}"
PY

# 7. Offline unit tests for scripts/pr-labels.py.
assert_pr_labels() {
  local case_name=$1
  local expected=$2
  shift 2
  local actual
  actual=$(python3 scripts/pr-labels.py --json "$@")
  if [ "$actual" != "$expected" ]; then
    printf 'FAIL [pr-labels %s]: expected %s, got %s\n' "$case_name" "$expected" "$actual" >&2
    exit 1
  fi
}

assert_pr_labels "feat + image/lsp/template" \
  '["area: image", "area: lsp", "area: template", "type: feature"]' \
  --title 'feat(lsp): add workspace symbol search' \
  --files image/rust-lsp/main.go template/.mcp.json

assert_pr_labels "fix + firewall/template" \
  '["area: firewall", "area: template", "type: bug"]' \
  --title 'fix(firewall): restrict port 53 egress' \
  --files template/.devcontainer/firewall/init-firewall.sh

assert_pr_labels "docs + all doc surfaces" \
  '["area: docs", "type: docs"]' \
  --title 'docs: update release recovery runbook' \
  --files docs/runbooks/image-release-recovery.md README.md AGENTS.md .claude/skills/kit-maintenance/SKILL.md

assert_pr_labels "root CLAUDE.md -> area: docs" \
  '["area: docs", "type: docs"]' \
  --title 'docs: add agent context pointers to CLAUDE.md' \
  --files CLAUDE.md

assert_pr_labels "chore(security) -> type: security" \
  '["area: ci", "type: security"]' \
  --title 'chore(security): enable push protection' \
  --files .github/workflows/pr-review.yml

assert_pr_labels "security prefix + copier.yml" \
  '["area: template", "type: security"]' \
  --title 'security: isolate cargo home' \
  --files copier.yml

assert_pr_labels "breaking feat(scope)!:" \
  '["area: template", "breaking", "type: feature"]' \
  --title 'feat(template)!: drop legacy answer key' \
  --files template/.kit-image-digest

assert_pr_labels "breaking feat!:" \
  '["area: template", "breaking", "type: feature"]' \
  --title 'feat!: drop legacy answer key' \
  --files template/.kit-image-digest

assert_pr_labels "ops(ci) + ci files" \
  '["area: ci", "type: chore"]' \
  --title 'ops(ci): wire automated PR labeling' \
  --files scripts/pr-labels.py tests/test-labels.sh .githooks/pre-commit justfile

assert_pr_labels "factory and .factory areas" \
  '["area: factory", "type: feature"]' \
  --title 'feat(factory): add Open Factory Spec manifest' \
  --files factory/factory.yaml .factory/hooks/protect-critical-files.sh .factory/settings.json

assert_pr_labels "config and .devcontainer -> area: ci" \
  '["area: ci", "type: chore"]' \
  --title 'chore(ci): update flags and maintainer devcontainer' \
  --files config/feature-flags.json config/rollout-channels.json .devcontainer/Dockerfile .devcontainer/devcontainer.json

assert_pr_labels "tools -> area: template" \
  '["area: template", "type: chore"]' \
  --title 'chore(template): pin copier image' \
  --files tools/copier/Dockerfile

assert_pr_labels "examples, CONTRIBUTING.md, CODE_OF_CONDUCT.md, SECURITY.md -> area: docs" \
  '["area: docs", "type: docs"]' \
  --title 'docs: add contributor and example guides' \
  --files examples/claude-stop-hook/README.md CONTRIBUTING.md CODE_OF_CONDUCT.md SECURITY.md

assert_pr_labels "CODE_OF_CONDUCT.md -> area: docs" \
  '["area: docs", "type: docs"]' \
  --title 'docs(community): add CODE_OF_CONDUCT.md' \
  --files CODE_OF_CONDUCT.md

assert_pr_labels "CODING_STANDARDS.md -> area: docs" \
  '["area: docs", "type: docs"]' \
  --title 'docs: update coding standards' \
  --files CODING_STANDARDS.md

assert_pr_labels "unknown prefix fallback" \
  '[]' \
  --title 'WIP experimental change' \
  --files LICENSE

assert_pr_labels "strict catalog membership filter" \
  '["area: ci"]' \
  --labels-file "$tmp/min.tsv" \
  --title 'feat!(factory): big change' \
  --files factory/factory.yaml scripts/pr-labels.py

assert_pr_labels "tracked Jinja .mcp.json -> area: lsp" \
  '["area: lsp", "area: template", "type: bug"]' \
  --title 'fix(lsp): update mcp config' \
  --files 'template/{% if with_lsp %}.mcp.json{% endif %}'

assert_pr_labels "tracked Jinja rust-lsp -> area: lsp" \
  '["area: lsp", "area: template", "type: bug"]' \
  --title 'fix(lsp): tune rust-lsp wrapper' \
  --files 'template/scripts/{% if with_lsp %}rust-lsp{% endif %}'

assert_pr_labels "tracked Jinja check-rust-lsp -> area: lsp" \
  '["area: lsp", "area: template", "type: bug"]' \
  --title 'fix(lsp): harden check-rust-lsp' \
  --files 'template/scripts/{% if with_lsp %}check-rust-lsp{% endif %}'

assert_pr_labels "tracked Jinja compose.firewall.yaml -> area: firewall" \
  '["area: firewall", "area: template", "type: bug"]' \
  --title 'fix(firewall): update firewall compose' \
  --files 'template/.devcontainer/{% if with_firewall %}compose.firewall.yaml{% endif %}'

assert_pr_labels "tracked Jinja firewall Dockerfile -> area: firewall" \
  '["area: firewall", "area: template", "type: bug"]' \
  --title 'fix(firewall): update firewall image' \
  --files 'template/.devcontainer/{% if with_firewall %}firewall{% endif %}/Dockerfile'

assert_pr_labels "tracked Jinja firewall init-firewall.sh -> area: firewall" \
  '["area: firewall", "area: template", "type: bug"]' \
  --title 'fix(firewall): restrict DNS egress' \
  --files 'template/.devcontainer/{% if with_firewall %}firewall{% endif %}/init-firewall.sh'

assert_pr_labels "unrelated template Jinja file -> only area: template" \
  '["area: template", "type: chore"]' \
  --title 'chore(template): update compose defaults' \
  --files 'template/.devcontainer/compose.yaml.jinja' 'template/AGENTS.md.jinja'

plain_out=$(python3 scripts/pr-labels.py --title 'chore(ci): auto-label' --files .github/workflows/pr-review.yml)
if [ "$plain_out" != $'area: ci\ntype: chore' ]; then
  printf 'FAIL [pr-labels newline output]: unexpected output:\n%s\n' "$plain_out" >&2
  exit 1
fi

# 8. Offline --fix-triage-conflicts tests with a stubbed gh binary.
cat > "$tmp/fake-audit-gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${FAKE_GH_LOG}"
if [[ "${1:-}" == "issue" && "${2:-}" == "view" ]]; then
  cat "${FAKE_GH_JSON}"
fi
exit 0
EOF
chmod 0755 "$tmp/fake-audit-gh"

cat > "$tmp/issue-stale-triage.json" <<'EOF'
{"number": 55, "labels": [{"name": "type: bug"}, {"name": "area: ci"}, {"name": "needs-triage"}, {"name": "P2"}]}
EOF
: > "$tmp/audit-gh.log"
out=$(GH_BIN="$tmp/fake-audit-gh" FAKE_GH_LOG="$tmp/audit-gh.log" FAKE_GH_JSON="$tmp/issue-stale-triage.json" \
  scripts/audit-labels --labels-file "$tmp/min.tsv" --issue 55 --repo owner/repo --fix-triage-conflicts)
grep -Fq "removed stale 'needs-triage' from issue #55" <<<"$out"
grep -Fq 'issue edit 55 --remove-label needs-triage --repo owner/repo' "$tmp/audit-gh.log"
grep -Fq 'audit-labels OK: 1 issue(s) conform' <<<"$out"

cat > "$tmp/issue-untriaged.json" <<'EOF'
{"number": 56, "labels": [{"name": "type: bug"}, {"name": "needs-triage"}]}
EOF
: > "$tmp/audit-gh.log"
GH_BIN="$tmp/fake-audit-gh" FAKE_GH_LOG="$tmp/audit-gh.log" FAKE_GH_JSON="$tmp/issue-untriaged.json" \
  scripts/audit-labels --labels-file "$tmp/min.tsv" --issue 56 --repo owner/repo --fix-triage-conflicts >/dev/null
if grep -Fq 'issue edit' "$tmp/audit-gh.log"; then
  printf 'FAIL [fix-triage untriaged issue]: unexpectedly removed a label\n' >&2
  exit 1
fi

cat > "$tmp/issue-priority-conflict.json" <<'EOF'
{"number": 57, "labels": [{"name": "type: bug"}, {"name": "area: ci"}, {"name": "needs-triage"}, {"name": "P0"}, {"name": "P1"}]}
EOF
: > "$tmp/audit-gh.log"
expect_fail "fix-triage keeps genuine priority conflicts strict" "conflicting priority labels" \
  env GH_BIN="$tmp/fake-audit-gh" FAKE_GH_LOG="$tmp/audit-gh.log" FAKE_GH_JSON="$tmp/issue-priority-conflict.json" \
  scripts/audit-labels --labels-file "$tmp/min.tsv" --issue 57 --repo owner/repo --fix-triage-conflicts
if grep -Fq 'issue edit' "$tmp/audit-gh.log"; then
  printf 'FAIL [fix-triage conflicting priorities]: unexpectedly removed a label\n' >&2
  exit 1
fi

expect_fail "fix-triage-conflicts requires --issue" "--fix-triage-conflicts requires --issue N" \
  scripts/audit-labels --labels-json '["type: bug", "area: ci", "P2"]' --fix-triage-conflicts

# 9. label-audit.yml wires the stale-triage auto-fix with issue label write access.
audit_wf="$root/.github/workflows/label-audit.yml"
grep -Fq 'issues: write' "$audit_wf"
grep -Fq -- '--fix-triage-conflicts' "$audit_wf"

printf 'labels test OK: catalog, audit-labels, sync-labels, pr-labels, and repo references verified\n'
