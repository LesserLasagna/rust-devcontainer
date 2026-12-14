# shellcheck shell=bash
# Shared by the hooks in .githooks/. Sourced, never run.

hooks_say() { printf 'hooks: %s\n' "$@" >&2; }

# hooks_fail LINE...: print LINEs and the escape hatch, then exit 1.
hooks_fail() {
  hooks_say "$@"
  hooks_say 'nothing was committed or pushed.' \
    '--no-verify skips the hooks; CI still runs the gate.'
  exit 1
}

HOOKS_TOP=$(git rev-parse --show-toplevel)
HOOKS_TMP=
trap 'if [ -n "$HOOKS_TMP" ]; then rm -rf "$HOOKS_TMP"; fi' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# hooks_new_tree: a fresh private directory in HOOKS_TMP, with HOOKS_TREE
# inside it for an exported tree. The gate reads the export, never the
# working tree, so unstaged edits cannot make a commit pass.
hooks_new_tree() {
  [ -z "$HOOKS_TMP" ] || rm -rf "$HOOKS_TMP"
  HOOKS_TMP=$(mktemp -d)
  HOOKS_TREE=$HOOKS_TMP/tree
  mkdir "$HOOKS_TREE"
}

# hooks_gate MODE: `just MODE` over HOOKS_TREE, in the hardened gate
# container from the host, or directly inside the dev container.
hooks_gate() {
  [ -x "$HOOKS_TREE/scripts/gate" ] \
    || hooks_fail 'the tree has no scripts/gate, so the hooks cannot gate it.'
  GATE_SNAPSHOT=1 "$HOOKS_TOP/scripts/in-container" --tree "$HOOKS_TREE" just "$1"
}
