#!/usr/bin/env bash
# Run the fork's local verification: cl-scope checks, cl-cordis checks (incl. K1),
# and ASDF test-op. With --mutants, also run both mutation suites.
# Usage: ./scripts/check-fork.sh [-v] [--mutants]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
RUN_MUTANTS=0
ARGS=()
for arg in "$@"; do
  case "$arg" in
    --mutants) RUN_MUTANTS=1 ;;
    *) ARGS+=("$arg") ;;
  esac
done

SBCL=${SBCL:-$(command -v sbcl || ls -d /nix/store/*-sbcl-*/bin/sbcl 2>/dev/null | sort | tail -1)}
[ -x "$SBCL" ] || { echo "no sbcl: set SBCL" >&2; exit 1; }

if [ -z "${CL_SCOPE_DIR:-}" ]; then
  CL_SCOPE_DIR=$(cd "$ROOT/../cl-scope" 2>/dev/null && pwd -P || true)
fi
[ -n "$CL_SCOPE_DIR" ] && [ -f "$CL_SCOPE_DIR/cl-scope.asd" ] || {
  echo "cl-scope not found: set CL_SCOPE_DIR to a checkout containing cl-scope.asd (with the fork's condition-wait fix)" >&2
  exit 1
}

# Keep FASLs out of both git worktrees and out of read-only ~/.cache in sandboxes
# (the ambient XDG_CACHE_HOME here points at ~/.cache, which is read-only in bwrap).
export XDG_CACHE_HOME=${LISP_FASL_CACHE:-$(cd "$ROOT/.." && pwd -P)/.cache/lisp-fasl}
export SBCL CL_SCOPE_DIR
mkdir -p "$XDG_CACHE_HOME"

echo "==> cl-scope check.sh"
(cd "$CL_SCOPE_DIR" && "$CL_SCOPE_DIR/check.sh" "${ARGS[@]}")

echo "==> cl-cordis check.sh (includes K1 cross-image parity)"
(cd "$ROOT" && "$ROOT/check.sh" "${ARGS[@]}")

echo "==> ASDF test-op (cl-cordis)"
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT
DIR="$TEST_TMP" "$SBCL" --noinform --non-interactive --no-sysinit --no-userinit \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd #P\"$CL_SCOPE_DIR/cl-scope.asd\")" \
  --eval "(asdf:load-asd #P\"$ROOT/cl-cordis.asd\")" \
  --eval '(let ((*error-output* (make-broadcast-stream))) (asdf:load-system "cl-cordis/test"))' \
  --eval '(sb-ext:exit :code (if (uiop:symbol-call :cl-cordis/test :run-all) 0 1) :abort t)'
rm -rf "$TEST_TMP"
trap - EXIT
echo "ok   ASDF load and test-op"

if [ "$RUN_MUTANTS" -eq 1 ]; then
  echo "==> cl-scope mutants.sh (serial)"
  (cd "$CL_SCOPE_DIR" && "$CL_SCOPE_DIR/mutants.sh")
  echo "==> cl-cordis mutants.sh (JOBS=${JOBS:-4})"
  (cd "$ROOT" && JOBS="${JOBS:-4}" "$ROOT/mutants.sh")
fi

echo "ALL FORK CHECKS PASSED"
