# Fork notes (`cl-cordis` + `cl-scope`)

This checkout is a local fork of [`nohzafk/cl-cordis`](https://github.com/nohzafk/cl-cordis), paired with a local fork of its required sibling dependency [`nohzafk/cl-scope`](https://github.com/nohzafk/cl-scope).

License: MIT (unchanged upstream `LICENSE`; copyright notices preserved).

## Locations, remotes, and upstream pins

| Repo | Local path | `origin` (our fork) | `upstream` | Pinned upstream commit (`main`) |
|---|---|---|---|---|
| `cl-cordis` | `/home/kirakira/code/cl-cordis` | `https://github.com/kiraboshi/cl-cordis` | `https://github.com/nohzafk/cl-cordis.git` | `b9b2e9d530b314757e7838e9373fd96f0bec4870` (2026-12-10) |
| `cl-scope` | `/home/kirakira/code/cl-scope` | `https://github.com/kiraboshi/cl-scope` | `https://github.com/nohzafk/cl-scope.git` | `14e9cd899bbe13de988ec4fd9c1bb2c2abc59d60` (2026-12-17) |

Both GitHub forks were created on 2026-12-31 under `kiraboshi` (public, standard GitHub forks of `nohzafk/*`). Neither package is in Quicklisp, and upstream tags no releases.

## Branch conventions

- **`main`** — clean mirror of `upstream/main` (tracks `origin/main` after push). Never commit directly on it. Sync from upstream and push with:
  `git fetch upstream && git checkout main && git merge --ff-only upstream/main && git push origin main`.
- **Topic branches** (`fix/...`) — small, self-contained fixes with regression tests. Kept free of fork-only version bumps so they can be submitted as clean upstream PRs.
- **`fork/main`** — our integration branch. Topic branches merge into `fork/main` (use `--no-ff` or fast-forward); fork-only packaging metadata (`cl-cordis.asd` version `0.2.1`) lives here.

### Patch stack on `fork/main`

`cl-cordis`:

1. `fix/load-text-read-eval` (`82055cd`): bind `*read-eval*` to `NIL` in `file-header` and `load-text`. Regression test `E9` fails on unpatched `cordis.lisp` (`#.` payloads execute in both readers) and passes with the fix.

`cl-scope` (must be on `fork/main` or `fix/sbcl-condition-wait-timeout`):

1. `fix/sbcl-condition-wait-timeout` (`dfcbda7`): re-acquire the mutex via `sb-thread:grab-mutex` when timed `sb-thread:condition-wait` returns `NIL` on timeout (3 sites in `wait-on` and `join`). On SBCL 2.6.9, timed-out `condition-wait` returns `NIL` *without* re-acquiring the mutex; unpatched `cl-scope` fails `T1` in `cl-cordis` and crashes its own test suite with an unowned mutex. Regression test `S26` fails on unpatched code with `held = (NIL T)`.

With both patches and unmodified test suites on SBCL 2.6.9 (default `CHECK_LIMIT` = 5 s):
- `cl-scope` `check.sh`: **45 passed, 0 failed** (44 upstream + `S26`), no leaked threads, exit 0.
- `cl-cordis` `check.sh`: **119 passed, 0 failed** (118 upstream + `E9`), `K1` cross-image parity ok, exit 0.
- `asdf:test-system "cl-cordis"`: passes.
- `cl-cordis/mutants.sh`: **every mutant caught (103/103)** with `JOBS=4` (upstream README says 72; actual count at `b9b2e9d` is 103).
- `cl-scope/mutants.sh`: **`every mutant caught`** (21/21 mutants, serial default `LIMIT=60`).

## Building and testing locally

`cl-cordis.asd` depends on ASDF system `"cl-scope"` and SBCL's built-in `sb-md5`. `cl-cordis` is SBCL-only; pre-emitted `cores/*.lisp` are loaded directly and **Bend and Bun are not needed** (do not edit `cores/*.lisp` by hand — they are generated from `bend/`).

Recommended entry point from this repo root:

```sh
# Runs cl-scope checks, cl-cordis check.sh (including K1), and asdf:test-system
./scripts/check-fork.sh

# Also print per-check detail
./scripts/check-fork.sh -v

# Also run both mutation suites (serial for cl-scope, JOBS=4 for cl-cordis by default)
./scripts/check-fork.sh --mutants
```

Manual environment notes:
- `SBCL`: defaults to `sbcl` on `PATH` or the newest `/nix/store/*-sbcl-*/bin/sbcl`. On this host SBCL 2.6.9 is `/nix/store/7agrxqk1w53m5z63jfqclvkilbj7xnaw-sbcl-2.6.9/bin/sbcl`. `sb-thread` and `sb-md5` are built into SBCL (do not `require` them via module provider).
- `CL_SCOPE_DIR`: defaults to sibling `../cl-scope`. The `check.sh` scripts prefer `CL_SCOPE_DIR` and `asdf:load-asd` it before loading `cl-cordis`.
- `XDG_CACHE_HOME`: DSH sandbox sessions mount `~/.cache` read-only, while the ambient `XDG_CACHE_HOME` points at `/home/kirakira/.cache`. `scripts/check-fork.sh` overrides `XDG_CACHE_HOME` to `../.cache/lisp-fasl` (outside both repos, so `git status` stays clean); override with `LISP_FASL_CACHE=/path` if you want it elsewhere. `cl-cordis/mutants.sh` inherits the exported `XDG_CACHE_HOME` from `check-fork.sh`.
- Do not edit `cordis.lisp`, `test.lisp`, `scope.lisp`, or `.asd` files while `mutants.sh` is running in that checkout: mutation runs read those working-tree files repeatedly. Only commit untracked files (or use another worktree) during a mutation run.

## Upstream sync workflow

```sh
git -C ../cl-scope fetch upstream
git -C ../cl-scope checkout main && git -C ../cl-scope pull --ff-only upstream main
git -C ../cl-scope checkout fork/main && git -C ../cl-scope merge upstream/main
git -C ../cl-scope push origin main fork/main

git fetch upstream
git checkout main && git merge --ff-only upstream/main && git push origin main
git checkout fork/main && git merge upstream/main
git push origin fork/main
# Rebase topic branches onto upstream/main before re-submitting or merging new ones.
```

Always re-run `./scripts/check-fork.sh` after merging upstream. If upstream merges one of our topic branches, drop our local topic branch and let `fork/main` take upstream's version (use `git merge` and resolve toward upstream once the equivalent patch is upstream).

## Known upstream constraints (for planned work on top)

Verified in `cordis.lisp` at `b9b2e9d` (see `/home/kirakira/code/cordis-cl-analysis/REPORT.md` and analysis notes):
- One global `*runtime*`, one `runtime-store` hash table with global `provide`-key uniqueness (`check` core refuses `dup-key`). No `ctx.isolate`.
- One runner thread executes all `:apply` functions and ledger disposers. By default a failing `:apply` parks the runner and refuses other ops (`component-parked`); pass `:abandon-on-error t` on components or `:abandon t` on ops for non-parking rollback. Keep `:apply` non-blocking (use `cordis:thread` for background work; `failure-reporter` for post-`apply` async failures).
- `inject` reads activation-time committed bindings for a flat key list; `value` is the live lookup. Non-remount `internal/update` and `.volatile()` config updates do not exist; `apply-config` rebuilds changed entries and is **not** rollback-transactional, whereas `replace-component` rolls back to the previous component/config/hook positions on candidate failure.
- Hooks (`define-hook`/`chain`) are single-input wrapper chains with `stale-inner` and JSON-safe `:remote` invocation tokens; there is no `ctx.on` 5-mode event bus (`emit`/`parallel`/`serial`/`bail`/`waterfall`/`Context.filter`). `watch` callbacks run under `runtime-lock`, so avoid them for plugin code.
- `eval-form` tracks top-level `defun`/`defmacro`/`defvar`/`defparameter` only — not `defmethod` or `defclass`.
- Planned integration facade (Option A): our own `Context` objects mapping `(realm . name)` to internal `cl-cordis` keys (cores intern opaque keys via `equal` tables), live `intercept` chains on `Context` objects, 5-mode event bus on `cordis:effect`, transactional config diffing on `replace-component`, and CLOS `remove-method` cleanup via `effect`.

## Context facade spike (`feat/context-facade` branch)

System `cl-cordis/context` (package `cl-cordis.context`, nickname `cctx`, files `context.lisp` and `context-test.lisp`) implements the Option A context layer on top of unmodified `cordis.lisp` and `cores/`:

- `isolate(ctx, name, &optional label)`: derives a child `Context` on the same backing fiber with its own realm token for `name`. Internal `cl-cordis` keys are `(list realm-token name)` (`equal`-compared), so separate realms never collide in `check`, `plan`, or `cascade` — two providers can supply `:llm` in two isolated scopes at once, and rebuilding one restarts only its own realm's consumers. Unlabeled `isolate` creates a fresh realm; equal `label` values join the same realm across different context paths.
- `mount(ctx, plugin, &key config id)` / `unmount(ctx)` / `make-plugin`: `mount` builds a per-mount `cordis` component mapping the plugin's `:inject`/`:provide` service names through `ctx`'s realm table, with automatic unique fiber ids. It calls plugin `apply` as `(apply plugin-ctx config)`. Default `abandon-on-error` is `T`: on activation failure, partial effects unwind and `mount` retires the failed fiber (releasing its declared keys and id) before re-signalling `cordis:component-abandoned`. `unmount` is idempotent and works even on blocked (`PENDING`) plugins.
- `get(ctx, name)` returns `(values value present-p)` (live lookup ignoring `inject`, like Cordis `ctx.get`). `inject(ctx, name)` calls `cordis:inject` wrapped in `in-fiber` on `ctx`'s backing fiber so it works from any thread and enforces declared keys. `set(ctx, name, value)` mutates the provider binding's value in place under `cl-cordis`'s lock with no dirty-key cascade (Cordis `ctx.set` semantics; verified readers are not restarted), and refuses non-owner fibers.
- `intercept(ctx, name, plist)` derives a persistent `Context` carrying a plist layer without touching fiber intercept slots (so no reloads). `intercept-config(ctx, name)` merges `[plugin defaults, root..leaf context intercept]` by shallow plist merge (later wins per key).

Run tests with `./scripts/check-fork.sh` (runs `cl-cordis/context/test` via `asdf:test-system "cl-cordis/context"` alongside upstream suites). Spike result on SBCL 2.6.9: **14 passed, 0 failed** (13 facade groups `X1`–`X13` + thread-leak/runtime-cleanup check), 0 compiler/style warnings, alongside upstream 45/0 (`cl-scope`) and 119/0 + K1 (`cl-cordis`).

Spike limitations (not yet implemented): no 5-mode `ctx.on`/`emit`/`waterfall` event bus yet; no non-remount `internal/update` or `.volatile()` config hook; `intercept-config` uses shallow plist merging (not per-service `merge-rule` functions); `set` calls internal `cl-cordis::` store/lock accessors (keeps `cordis.lisp` untouched); still inherits `cl-cordis`'s single runner thread and non-blocking `apply` rule; `Context` wrappers are not yet bound into `cl-cordis` `chain` wrapper tokens (`:remote` invocation contexts still bind `*fiber*`, which `inject`/`effect` honor via `in-fiber` only when passed `ctx`).
