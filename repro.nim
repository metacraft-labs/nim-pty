## Reprobuild project file for nim-pty.
##
## **Typed-Cross-Project-Deps rollout, Wave-0 leaf.** ``nim-pty`` is a
## cross-platform pseudo-terminal library — the load-bearing POSIX backend
## (``src/nim_pty/posix.nim``, ``openpty``/hand-rolled ``fork``+``execve``)
## plus a documented Windows ConPTY stub. It is a pure-Nim leaf: its only
## build inputs are its own ``src/`` tree and the system libc (``-lutil`` on
## Linux for ``openpty``/``forkpty``). It has NO in-scope sibling build
## dependency, so the ``uses:`` block is just the toolchain floor — there is
## no ``uses: "<sibling>"`` edge.
##
## A Mode 1 / Mode 3 hybrid (per
## ``reprobuild-specs/Three-Mode-Convention-System.md``) modelled on the
## canonical ``runquota/repro.nim`` / ``codetracer-trace-format-nim/repro.nim``
## / ``nim-stackable-hooks/repro.nim`` recipes:
##
## * Declares the upstream tool floor via ``uses:`` so consumers that depend
##   on this repo (``uses: "nim_pty"`` — the IsoNim-TUI test harness /
##   ``nim-libvterm`` layer on top) pick up the same toolchain the nimble
##   file's ``requires "nim >= 2.0.0"`` implies.
## * Declares ``library nim_pty`` so consumers can express a workspace
##   dependency on this repo. The importable surface is the ``src/`` tree
##   (``src/nim_pty.nim`` — the umbrella that re-exports the platform
##   backend); consumers ``import nim_pty``.
## * Emits, per runnable test file under ``tests/``, a BUILD edge
##   (``buildNimUnittest.build``) that compiles ``build/test-bin/<stem>`` and
##   an EXECUTE edge (``edge.testBinary.run``) that runs it — the two-edge
##   test template from ``reprobuild-specs/Package-Model.md`` §"The test
##   template". BUILD halves collect into ``test-builds``; EXECUTE halves
##   collect into ``test`` so ``repro build test`` / ``repro test``
##   materialise the runnable closure.
##
## **Module search path + compile flags.** nim-pty ships no
## ``config.nims`` / ``nim.cfg``; its ``Justfile`` supplies
## ``--path:src --path:tests`` on every ``nim c``. Of those,
## ``--path:tests`` is redundant — every test lives in ``tests/`` and
## ``import test_helpers`` resolves from the compiled file's own directory
## (Nim's implicit search path). Only ``--path:src`` is load-bearing (for
## ``import nim_pty``), so each BUILD edge passes ``paths = @["src"]``.
## ``src`` is added to ``extraInputs`` so the whole backend tree is a
## declared input of the compile.
##
## **The test matrix point.** ``just test`` runs ``test-orc``: every test file
## under ``--mm:orc --threads:on`` in three compile modes, ``-d:release``,
## ``-d:debug`` and ``-d:danger``. The graph reproduces all three: each test
## file gets one BUILD + EXECUTE pair per mode (``testProfiles`` below), with
## its own binary (``build/test-bin/<stem>`` for release, ``<stem>_debug`` and
## ``<stem>_danger`` for the other two), its own action ids and therefore its
## own nimcache. ``--mm:orc`` comes from ``mm:``, the mode from ``defines:``
## and ``--threads:on`` from the wrapper's default ``threadsOn``.
##
## The Justfile's ``nim-flags`` also pass ``--skipParentCfg --skipUserCfg
## --styleCheck:usages --styleCheck:error``. The engine compile reads the
## repository-root ``config.nims`` (it does not pass ``--skipParentCfg``), and
## that file turns the same style gate on for every compile in the checkout,
## so a style violation fails these BUILD edges as it fails the Justfile's
## ``nim c``. The hermeticity switches change nothing in the produced binary.
##
## **Linking.** The nimble file adds ``passL: "-lutil"`` under
## ``when defined(linux)`` (glibc splits ``openpty``/``forkpty`` into
## ``libutil``; harmless-but-required on the older systems in the test
## matrix). The DSL ``nim.c`` edge does not run the nimble file, so the
## Linux BUILD edges pass ``extraPassL = @["-lutil"]`` explicitly to
## reproduce it. The flag is gated ``when defined(linux)`` at extraction —
## macOS/Windows folded these into libc and need no ``-lutil``.
##
## **Per-test platform gating.** Every test file under ``tests/`` self-adapts
## to its target OS via ``when defined(...)`` in the file itself; the edges
## here mirror that so the corpus this host runs matches what the repo's own
## ``nim c -r`` would run. Reading each file's imports + guards:
##
##   * ``test_pty_spawn_echo`` / ``test_pty_signals`` / ``test_pty_window_size``
##     / ``test_utf8_split`` / ``test_no_leaks`` — all ``import nim_pty`` +
##     ``test_helpers`` and exercise the POSIX backend / ``/proc``. On this
##     Linux host they compile + run to exit 0. (``test_no_leaks`` guards
##     every body with ``ifLinux``; ``test_pty_signals`` imports ``std/posix``
##     — both POSIX-only, but this IS a POSIX host so they run here.)
##   * ``test_pty_cross_platform`` — ``when defined(windows): skip()`` inside
##     each ``test``; the non-Windows arm runs the real ``cat`` round-trip.
##     Runs to exit 0 on Linux/macOS.
##   * ``test_api_invariants`` — pure-API ``unittest`` with no OS gate; runs
##     everywhere ``nim_pty`` compiles. Runs on this host.
##   * ``test_pty_inherited_fds`` — POSIX backend (descriptor inheritance
##     across the hand-rolled ``fork``+``execve``); in the POSIX list.
##   * ``test_pty_posix_contract`` — POSIX backend (``openPty`` descriptor
##     flags, the child's terminal wiring, ``read``/``write`` semantics;
##     imports ``std/posix``); in the POSIX list.
##   * ``test_nimcache_is_worktree_local`` — no OS gate; runs ``nim dump``
##     against this checkout to check the ``config.nims`` nimcache layout.
##   * ``smoke.nim`` — a runnable ``main()`` (``import nim_pty``, spawn
##     ``echo``, read, wait). Its own header says "not part of the official
##     suite"; the repo's ``Justfile`` never lists it in ``tests`` and never
##     ``nim c -r``s it except via the opt-in ``test-readme`` recipe. It is a
##     runnable smoke program rather than a suite member, so — matching the
##     repo's own test-set — it gets NO edge here.
##   * ``test_helpers.nim`` — a SHARED utility module (``findBin`` /
##     ``inheritedEnv`` / ``readUntil`` / RSS+FD introspection) imported by
##     the other tests. It defines no ``suite`` / ``when isMainModule`` and
##     is never compiled as a standalone binary (the ``Justfile`` omits it
##     from ``tests``), so it gets NO execute edge — only a transitive input
##     of the tests that ``import`` it.
##
## No test file in this repo is host-exclusive to Windows/macOS in a way that
## makes it uncompilable on Linux: every one either has no OS gate or a
## ``when defined(windows): skip() else: <real body>`` in-test guard, so all
## runnable tests are in the Linux and macOS graphs. On Windows the backend
## is the documented ConPTY stub, so the POSIX-backend tests are not run
## there: the portable tests run, and the backend tests that use only the
## public surface are compiled (build edge, no execute edge) as the stub's
## compile-only path.
##
## **Tool provisioning.** ``defaultToolProvisioning "path"`` matches the
## canonical recipes: the nix dev shell puts ``nim`` + ``gcc`` on ``PATH``,
## so the weak-local PATH resolver is the right default. Without it
## ``repro build`` refuses to run with "typed tool provisioning is required
## for uses declarations".

import repro_project_dsl
import repro_dsl_stdlib/foreign_env

# ``ct_test_nim_unittest`` supplies the ``buildNimUnittest.build(...)``
# typed-tool used by every test BUILD edge and the ``edge.testBinary.run(...)``
# UFCS dispatch for the EXECUTE edges. It re-exports ``repro_project_dsl`` so
# the import order is unimportant. Like the ``nim-stackable-hooks`` leaf
# recipe, this file does NOT import ``ct_test_runner_install`` (engine-coupled,
# reprobuild-internal): the execute edges route through the engine's default
# direct-binary runner (run the binary, key on exit status), which is exactly
# the exit-0 verification this corpus needs — Nim ``unittest`` prints per-suite
# results and exits non-zero on failure.
import ct_test_nim_unittest

type
  PtyTestSpec = object
    ## One entry per runnable test file. ``source`` is the repo-relative
    ## ``.nim`` path; ``binary`` is the ``build/test-bin/<stem>`` output.
    source: string
    binary: string

const posixBackendTestSpecs: seq[PtyTestSpec] = @[
  # Tests that drive the real POSIX backend (``openpty``/``fork``/``execve``,
  # signals, ``/proc``). They run on Linux and macOS. On Windows the backend
  # is the documented ConPTY stub (L1: every call raises
  # ``PtyUnimplementedError``), so running them there would only exercise
  # the stub's refusal; L1 asks for the stub's compile-only path instead.
  PtyTestSpec(source: "tests/test_pty_spawn_echo.nim",
    binary: "build/test-bin/test_pty_spawn_echo"),
  PtyTestSpec(source: "tests/test_pty_signals.nim",
    binary: "build/test-bin/test_pty_signals"),
  PtyTestSpec(source: "tests/test_pty_no_child_signals.nim",
    binary: "build/test-bin/test_pty_no_child_signals"),
  PtyTestSpec(source: "tests/test_pty_window_size.nim",
    binary: "build/test-bin/test_pty_window_size"),
  PtyTestSpec(source: "tests/test_no_leaks.nim",
    binary: "build/test-bin/test_no_leaks"),
  PtyTestSpec(source: "tests/test_utf8_split.nim",
    binary: "build/test-bin/test_utf8_split"),
  PtyTestSpec(source: "tests/test_pty_inherited_fds.nim",
    binary: "build/test-bin/test_pty_inherited_fds"),
  PtyTestSpec(source: "tests/test_pty_posix_contract.nim",
    binary: "build/test-bin/test_pty_posix_contract"),
]

const windowsStubCompileSpecs: seq[PtyTestSpec] = @[
  # The POSIX-backend tests that use only the public ``nim_pty`` surface
  # (no ``std/posix``). On Windows they are compiled, not run, against the
  # stub: that is the L1 "compile-only path" which proves the stub keeps
  # every signature cross-platform consumers call. ``test_pty_signals`` and
  # ``test_no_leaks`` import ``std/posix`` and cannot compile there.
  PtyTestSpec(source: "tests/test_pty_spawn_echo.nim",
    binary: "build/test-bin/test_pty_spawn_echo"),
  PtyTestSpec(source: "tests/test_pty_window_size.nim",
    binary: "build/test-bin/test_pty_window_size"),
  PtyTestSpec(source: "tests/test_utf8_split.nim",
    binary: "build/test-bin/test_utf8_split"),
]

const portableTestSpecs: seq[PtyTestSpec] = @[
  # Tests that run on every platform: each has no OS gate or an in-``test``
  # ``when defined(windows): skip() else: <body>`` guard.
  PtyTestSpec(source: "tests/test_pty_cross_platform.nim",
    binary: "build/test-bin/test_pty_cross_platform"),
  PtyTestSpec(source: "tests/test_api_invariants.nim",
    binary: "build/test-bin/test_api_invariants"),
  # Runs ``nim dump`` against this checkout to check that every compile keeps
  # its nimcache inside the checkout (``config.nims``); its execute edge
  # declares the files that probe reads and the ``nim`` it runs.
  PtyTestSpec(source: "tests/test_nimcache_is_worktree_local.nim",
    binary: "build/test-bin/test_nimcache_is_worktree_local"),
]

type
  PtyTestProfile = object
    ## One compile mode of the Justfile's ``test-orc`` (``_matrix orc <mode>
    ## on``). ``suffix`` keeps each mode's binary, action ids and nimcache
    ## apart; release keeps the historical unsuffixed names.
    define: string
    suffix: string

const testProfiles: seq[PtyTestProfile] = @[
  PtyTestProfile(define: "release", suffix: ""),
  PtyTestProfile(define: "debug", suffix: "_debug"),
  PtyTestProfile(define: "danger", suffix: "_danger"),
]

const nimcacheProbeSource = "tests/test_nimcache_is_worktree_local.nim"

package nim_pty:
  devEnv:
    when not defined(windows):
      useFlakeDevShell()

  defaultToolProvisioning "path"

  uses:
    # Toolchain floor — the PATH-resolvable binaries the build needs. ``nim``
    # compiles every test binary (the ``buildNimUnittest.build`` edges below,
    # matching the nimble file's ``requires "nim >= 2.0.0"``); ``gcc`` is the
    # C back-end ``nim c`` shells out to and the linker that consumes the
    # ``-lutil`` ``passL`` on Linux. Sufficient for the path-mode resolver
    # under ``nix develop``.
    "nim >=2.0"
    when defined(macosx):
      "clang >=12"
    else:
      "gcc >=12"
    # The Justfile's direct recipes (``test-orc`` and the rest of the matrix)
    # run inside this environment on every leg. On
    # Linux and macOS the flake dev shell already supplies both tools; on
    # Windows nothing else does, so they are declared here (as
    # nim-stackable-hooks does). `sh` supplies the bash the Justfile's
    # `set shell` names.
    "just >=1"
    "sh"

  # Library declaration — the ``src/`` tree the tests put on ``--path`` is
  # importable when this package is consumed via ``uses: "nim_pty"``. The
  # umbrella is ``src/nim_pty.nim`` (it re-exports the platform backend);
  # consumers ``import nim_pty``.
  library nim_pty

  build:
    # Two-edge test template (Package-Model.md §"The test template"): one
    # compile BUILD edge + one EXECUTE edge per runnable test file. BUILD
    # halves collect into ``test-builds`` (compile verification); EXECUTE
    # halves collect into ``test`` so ``repro test`` / ``repro build test``
    # materialise the runnable closure (each execute edge transitively
    # depends on its build edge).
    #
    # ``paths = @["src"]`` supplies ``--path:src`` (nim-pty has no
    # ``config.nims``; only ``import nim_pty`` needs it — ``import
    # test_helpers`` resolves from the compiled file's own ``tests/`` dir).
    # ``src`` is an ``extraInput`` so the whole backend tree is a declared
    # input of every compile.
    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]

    # ``-lutil`` is Linux-only (glibc splits ``openpty``/``forkpty`` into
    # ``libutil``); gated at extraction so macOS/Windows compiles omit it.
    const linuxPassL =
      when defined(linux): @["-lutil"]
      else: @[]

    # Serialise the EXECUTE edges through a capacity-1 build pool. Every
    # nim-pty test allocates a real pty and forks+execs real child
    # processes (``echo`` / ``stty`` / ``sh`` / ``sleep``); several of them
    # assert on sub-100ms read windows against that child's output
    # (``test_pty_window_size``'s "running session" resize test reads the
    # first ``stty size`` within a 50ms window). Running the whole corpus
    # concurrently — especially under a saturated host during the
    # cross-repo rollout — starves those child forks of scheduler time and
    # makes the timing-sensitive reads flake. A capacity-1 pool sequences
    # the pty tests so each runs with the CPU headroom its own fork+exec
    # timing needs. This changes ONLY scheduling: no ``check`` is skipped,
    # relaxed, or removed — every test still runs in full to exit 0. The
    # BUILD (compile) edges stay unpooled and parallel.
    let ptyPool = buildPool("nim_pty.pty-serial", 1'u32)
    discard ptyPool

    proc emitTestPair(source, baseBinary: string; profile: PtyTestProfile;
                      buildActions, executeActions: var seq[BuildActionDef];
                      execute = true) =
      let binary = baseBinary & profile.suffix
      var lastSlash = -1
      for i in 0 ..< binary.len:
        if binary[i] == '/' or binary[i] == '\\':
          lastSlash = i
      let stem =
        if lastSlash >= 0: binary[lastSlash + 1 .. ^1]
        else: binary
      let edge = buildNimUnittest.build(
        source = source,
        binary = binary,
        defines = @[profile.define],
        paths = @["src"],
        mm = "orc",
        extraPassL = linuxPassL,
        # ``config.nims`` carries the style gate and the nimcache layout, so
        # it is an input of every compile.
        extraInputs = @["src", "config.nims"],
        actionId = "nim_pty.test_build." & stem)
      # Retain the genuine declared native C backend in every compile scope.
      when defined(macosx):
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["clang"])
      else:
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["gcc"])
      buildActions.add(edge.action)
      if not execute:
        return
      # The nimcache probe runs ``nim dump`` on this checkout's modules, which
      # reads the sources, ``config.nims`` and the nimble file.
      let runtimeInputs =
        if source == nimcacheProbeSource:
          @["src", "tests", "config.nims", "nim_pty.nimble"]
        else: newSeq[string]()
      # ``registerImplicitName = false`` because the BUILD edge already owns
      # the binary basename as the implicit target name; the explicit
      # ``actionId`` is the execute edge's selector (two-edge shape).
      let executeEdge = edge.testBinary.run(
        actionId = "nim_pty.test_execute." & stem,
        pool = "nim_pty.pty-serial",
        registerImplicitName = false,
        extraInputs = runtimeInputs)
      if source == nimcacheProbeSource:
        appendRegisteredActionToolIdentityRefs(executeEdge.id, ["nim"])
      executeActions.add(executeEdge)

    for profile in testProfiles:
      for spec in portableTestSpecs:
        emitTestPair(spec.source, spec.binary, profile,
          testBuildActions, testExecuteActions)
      when not defined(windows):
        for spec in posixBackendTestSpecs:
          emitTestPair(spec.source, spec.binary, profile,
            testBuildActions, testExecuteActions)

    when defined(windows):
      # ``just build`` on Windows compiles these in release only.
      for spec in windowsStubCompileSpecs:
        emitTestPair(spec.source, spec.binary, testProfiles[0],
          testBuildActions, testExecuteActions, execute = false)

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)
