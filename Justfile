## Justfile — nim-pty.
##
## Recipe taxonomy:
##   * Top-level aggregates: `build`, `test`, `lint`, `format` / `fmt`.
##   * `build` and `test` are `repro build` and `repro test`: the graph in
##     `repro.nim` compiles and runs every test file in the three `test-orc`
##     modes (orc + threads:on with -d:release, -d:debug, -d:danger). The
##     full charter matrix lives under `test-all` and the per-axis recipes
##     (`test-orc`, `test-arc`, `test-asan`, etc.), which call `nim`
##     directly — those are what CI invokes per matrix cell.
##   * Hermetic flags (`--skipParentCfg --skipUserCfg`) are baked into
##     `nim-flags` so every invocation gets the same isolation.
##   * `--skipParentCfg` also switches off the repo-root `config.nims`, which
##     keeps every nimcache inside this checkout, so every `nim` invocation
##     below names its own `--nimcache:` under `.nimcache/`, in the same
##     layout the config uses: `.nimcache/<module dir>/<module>_<d|r|check>`.

set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

alias t := test
alias fmt := format

# Path lookups — keep the source layout discoverable.
src-paths := "--path:src --path:tests"

# Hermetic + style checks — applied to every nim invocation in this file.
# `-lutil` supplies openpty/forkpty on POSIX; MinGW has no libutil.
nim-flags := "--skipParentCfg --skipUserCfg --styleCheck:usages --styleCheck:error" + if os() == "windows" { "" } else { " --passL:-lutil" }

# Per-checkout nimcache (see config.nims), relative to the recipe working
# directory, which is this file's directory.  Nim's default,
# `~/.cache/nim/<module>_<d|r>`, is shared by every checkout on the machine.
# (Relative on purpose: an absolute Windows path would lose its backslashes
# in the bash recipes that the Windows CI lane runs.)
nimcache := ".nimcache"

# The ordered list of test files the direct `nim` recipes below run. A new
# test_*.nim goes here AND in `repro.nim`, which is what `just test` runs.
# The first eight drive the real POSIX backend. On Windows the backend is the
# documented ConPTY stub (L1), so there they are not run; the three that use
# only the public surface are compiled by `build` (the stub's compile-only
# path), and `test_pty_signals` / `test_no_leaks` import std/posix.
posix-backend-tests := "tests/test_pty_spawn_echo.nim tests/test_pty_inherited_fds.nim tests/test_pty_posix_contract.nim tests/test_pty_signals.nim tests/test_pty_no_child_signals.nim tests/test_pty_window_size.nim tests/test_no_leaks.nim tests/test_utf8_split.nim"
portable-tests := "tests/test_pty_cross_platform.nim tests/test_api_invariants.nim tests/test_nimcache_is_worktree_local.nim"
windows-stub-compile-tests := "tests/test_pty_spawn_echo.nim tests/test_pty_window_size.nim tests/test_utf8_split.nim"
tests := if os() == "windows" { portable-tests } else { posix-backend-tests + " " + portable-tests }
build-tests := if os() == "windows" { tests + " " + windows-stub-compile-tests } else { tests }

# --- Default targets (per repo-requirements.md) ---

# Build: the repro graph. This library has no product binary, so a bare
# `repro build` builds what its graph declares outside the `test` collection:
# every test binary, in each of the three `test-orc` modes (release, debug,
# danger). The graph is `repro.nim`.
build:
    repro build

# Test: the repro graph's `test` collection, which compiles and runs every
# test file in the three modes `test-orc` covers (orc + threads:on with
# -d:release, -d:debug and -d:danger), under the same style gate (config.nims).
# `test-orc` and the other matrix recipes below still call `nim` directly.
test:
    repro test

# Lint: nim check + nixfmt --check.
lint: lint-nim lint-nix

lint-nim:
    @mkdir -p test-logs
    nim check {{nim-flags}} {{src-paths}} --mm:orc --nimcache:{{nimcache}}/src/nim_pty_check src/nim_pty.nim 2>&1 | tee test-logs/lint-nim.log
    @for t in {{tests}}; do \
      echo "Checking $t"; \
      nim check {{nim-flags}} {{src-paths}} --mm:orc --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_check $t 2>&1 | tee -a test-logs/lint-nim.log; \
    done

lint-nix:
    nixfmt --check flake.nix

format: format-nim format-nix

format-nim:
    @if command -v nimpretty >/dev/null 2>&1; then \
      nimpretty src/nim_pty.nim src/nim_pty/*.nim tests/*.nim; \
    else \
      echo "nimpretty not available; skipping Nim formatting"; \
    fi

format-nix:
    nixfmt flake.nix

# Single-source-of-truth version bump.
bump-version version:
    sed -i 's/^version[[:space:]]*=.*/version       = "{{version}}"/' nim_pty.nimble

# --- Charter matrix (memory managers x compile modes x threading) ---
#
# Each `test-<axis>` recipe runs the full test list under one configuration.
# CI runs them in parallel via the matrix in .github/workflows/ci.yml.

# Memory-manager axes.
test-arc:
    just _matrix arc release on
    just _matrix arc debug on
    just _matrix arc danger on

test-orc:
    just _matrix orc release on
    just _matrix orc debug on
    just _matrix orc danger on

test-refc:
    just _matrix refc release on
    just _matrix refc debug on
    just _matrix refc danger on

# Threading off — only meaningful on a couple of points; expensive to do
# combinatorially.
test-threads-off:
    just _matrix orc release off
    just _matrix arc release off

# Sanitizers (Linux/amd64 only). Each recipe builds with -d:useMalloc and
# clang+sanitizer flags. We intentionally use `-d:release` AND `-d:danger`
# so we cover both the optimisation level Nim runs benchmarks at AND the
# "live release" build users will see — sanitizers catch different bugs in
# each.
#
# NB: on Nix-managed systems Nim's `--cc:clang` doesn't always resolve to
# the actual clang binary because the Nim wrapper substitutes `$CC` /
# `$CXX` for both `clang.exe` and `gcc.exe`. We therefore export
# `CC=clang` / `CXX=clang++` for these recipes so Nim ends up calling the
# right compiler. Inside `nix develop` clang is on PATH; outside, the
# `clang` package in flake.nix's devShell ensures it.
test-asan:
    @mkdir -p test-logs
    @for mode in release danger; do \
      for t in {{tests}}; do \
        echo "[asan/$mode] $t"; \
        CC=clang CXX=clang++ \
        nim c {{nim-flags}} {{src-paths}} \
          --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
          --mm:orc -d:$mode -d:useMalloc \
          --cc:clang \
          --passC:-fsanitize=address --passL:-fsanitize=address \
          --debugger:native \
          -r $t 2>&1 | tee -a test-logs/asan-$mode.log; \
      done; \
    done

test-ubsan:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[ubsan] $t"; \
      CC=clang CXX=clang++ \
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        --mm:orc -d:release -d:useMalloc \
        --cc:clang \
        --passC:-fsanitize=undefined --passL:-fsanitize=undefined \
        -r $t 2>&1 | tee -a test-logs/ubsan.log; \
    done

test-tsan:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[tsan] $t"; \
      CC=clang CXX=clang++ \
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        --mm:orc -d:release -d:useMalloc --threads:on \
        --cc:clang \
        --passC:-fsanitize=thread --passL:-fsanitize=thread \
        -r $t 2>&1 | tee -a test-logs/tsan.log; \
    done

test-lsan:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[lsan] $t"; \
      CC=clang CXX=clang++ \
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        --mm:orc -d:release -d:useMalloc \
        --cc:clang \
        --passC:-fsanitize=leak --passL:-fsanitize=leak \
        -r $t 2>&1 | tee -a test-logs/lsan.log; \
    done

# Valgrind memcheck — the secondary leak verification beyond LSan.
#
# `--child-silent-after-fork=yes` is required because nim-pty's tests fork
# (and then exec) child processes; without it valgrind reports spurious
# "leaks" from the brief window between fork and exec where the child
# inherits the parent's heap. We also use `${PIPESTATUS[0]}` so the `tee`
# pipe doesn't mask valgrind's `--error-exitcode=1` — otherwise the recipe
# would always exit 0 even when valgrind detected real errors.
test-valgrind:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p test-logs
    for t in {{tests}}; do
      out=test-logs/valgrind-$(basename $t .nim)
      echo "[valgrind] $t"
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        --mm:orc -d:release -d:useMalloc \
        --debugger:native \
        -o:$out $t 2>&1 | tee -a test-logs/valgrind.log
      valgrind --leak-check=full --show-leak-kinds=all --error-exitcode=1 \
        --child-silent-after-fork=yes \
        --suppressions=tests/valgrind.supp \
        $out 2>&1 | tee -a test-logs/valgrind.log
    done

# Heavy-weight (100k cycle) leak tests — opt-in.
test-leaks-heavy:
    @mkdir -p test-logs
    nim c {{nim-flags}} {{src-paths}} \
      --nimcache:{{nimcache}}/tests/test_no_leaks_r \
      --mm:orc -d:release -d:nimPtyHeavy \
      -r tests/test_no_leaks.nim 2>&1 | tee test-logs/leaks-heavy.log

# Convenience aggregate: everything CI runs on a Linux runner.
test-all: test-arc test-orc test-refc test-threads-off
    @echo "Charter primary matrix complete."

# Internal: one matrix cell.  $1=mm, $2=mode, $3=threads
_matrix mm mode threads:
    @mkdir -p test-logs
    @case "{{mode}}" in debug) sfx=_d;; *) sfx=_r;; esac; \
    for t in {{tests}}; do \
      echo "[{{mm}}/{{mode}}/threads:{{threads}}] $t"; \
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)$sfx \
        --mm:{{mm}} -d:{{mode}} --threads:{{threads}} \
        -r $t 2>&1 | tee -a test-logs/{{mm}}-{{mode}}-threads-{{threads}}.log; \
    done

# Clean test-logs and nim caches — useful before a fresh CI-style run.
clean:
    rm -rf test-logs nim-cache .nimcache
    find tests -maxdepth 1 -type f -executable -name "test_*" -not -name "*.nim" -delete

# Benchmarks — placeholder for L1; real benchmarks land with L2/L3 perf work.
# Kept here so `just bench` resolves on every Metacraft repo.
bench:
    @echo "nim-pty has no benchmarks yet — see L2/L3 milestones for perf work."

# Run the example program in README.md to make sure the docs stay accurate.
test-readme:
    @mkdir -p test-logs
    nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release \
      --nimcache:{{nimcache}}/tests/smoke_r \
      -r tests/smoke.nim 2>&1 | tee test-logs/readme.log

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh
