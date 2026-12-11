## test_pty_signals.nim — L1 mandatory test (test_pty_send_signal).
##
## Verifies that signals delivered via `sendSignal` reach the child and
## propagate through to the recorded exit code. Per POSIX convention,
## a child terminated by signal `N` reports an exit code that we encode
## as `-N` in `PtySession.code` (matching the spec in posix.nim).
##
## It also pins the rest of the child-lifecycle surface: `terminate`'s
## SIGTERM-then-SIGKILL escalation, `isAlive` / `exitCode` / `waitExitCode`
## each reaping on their own, and `close` hanging up and reaping a running
## child.

import std/[options, posix, strutils, times, unittest]
import nim_pty
import test_helpers

var pPid {.importc: "P_PID", header: "<sys/wait.h>".}: cint

proc waitForExitWithoutReaping(pid: Pid) =
  ## Block until the child has exited but leave it unreaped (WNOWAIT), so
  ## the session's own calls are still the ones that must reap it.
  var info: SigInfo
  while waitid(pPid, Id(pid), info, WEXITED or WNOWAIT) == -1:
    doAssert errno == EINTR, "waitid failed: errno=" & $errno

suite "L1: signal delivery":

  test "SIGTERM terminates a sleep":
    let bin = requireBin("sleep")
    var sess = spawnPty(bin, ["10"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    # Give the child a moment to actually start.
    var ts = Timespec(tv_sec: posix.Time(0), tv_nsec: 50_000_000)
    discard nanosleep(ts, ts)
    sendSignal(sess, SIGTERM)
    let exit = waitExitCode(sess)
    # Signal-induced exit codes are encoded as -signum.
    check exit == -int(SIGTERM)

  test "SIGINT terminates a sleep":
    let bin = requireBin("sleep")
    var sess = spawnPty(bin, ["10"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    var ts = Timespec(tv_sec: posix.Time(0), tv_nsec: 50_000_000)
    discard nanosleep(ts, ts)
    sendSignal(sess, SIGINT)
    let exit = waitExitCode(sess)
    check exit == -int(SIGINT)

  test "SIGKILL is unblockable":
    let bin = requireBin("sleep")
    var sess = spawnPty(bin, ["10"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    var ts = Timespec(tv_sec: posix.Time(0), tv_nsec: 50_000_000)
    discard nanosleep(ts, ts)
    sendSignal(sess, SIGKILL)
    let exit = waitExitCode(sess)
    check exit == -int(SIGKILL)

  test "terminate() reaps a stubborn child":
    # The child acknowledges the installed trap before termination begins.
    # exec keeps the stubborn process at the session's actual child PID.
    let shellBin = requireBin("sh")
    const ready = "NIM_PTY_TERM_IGNORED_READY"
    var sess = spawnPty(shellBin,
      ["-c", "trap '' TERM; printf '" & ready & "\n'; exec sleep 30"],
      inheritedEnv(), SpawnOptions(cols: 80, rows: 24))
    defer: terminate(sess)
    let output = readUntil(sess, ready, initDuration(seconds = 5))
    require output.contains(ready)
    terminate(sess)
    check sess.exitCode().isSome
    let code = sess.exitCode().get
    # The acknowledged child ignores SIGTERM, so it must die from SIGKILL.
    check code == -int(SIGKILL)

  test "isAlive reflects child state":
    let bin = requireBin("sleep")
    var sess = spawnPty(bin, ["1"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    check isAlive(sess)
    sendSignal(sess, SIGTERM)
    discard waitExitCode(sess)
    check (not isAlive(sess))

  test "waitExitCode blocks until the child exits and reports its status":
    let shellBin = requireBin("sh")
    var sess = spawnPty(shellBin, ["-c", "exit 4"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    check waitExitCode(sess) == 4

  test "terminate() stops a cooperative child with SIGTERM":
    let bin = requireBin("sleep")
    var sess = spawnPty(bin, ["30"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    terminate(sess)
    check sess.exitCode() == some(-int(SIGTERM))

  test "terminate() lets a child's SIGTERM handler finish":
    # The handler exits 5 within microseconds of SIGTERM (the loop runs a
    # builtin, so the shell checks for traps continuously), far inside the
    # ~250 ms grace period `terminate` gives before SIGKILL.
    # Timing margin: microseconds vs 250 ms; safe because the handler needs
    # no I/O or scheduling beyond one trap check in a busy shell.
    let shellBin = requireBin("sh")
    const ready = "NIM_PTY_TERM_TRAPPED_READY"
    var sess = spawnPty(shellBin,
      ["-c", "trap 'exit 5' TERM; printf '" & ready &
          "\n'; while :; do :; done"],
      inheritedEnv(), SpawnOptions(cols: 80, rows: 24))
    defer: terminate(sess)
    require readUntil(sess, ready, initDuration(seconds = 5)).contains(ready)
    terminate(sess)
    check sess.exitCode() == some(5)

  test "isAlive alone notices that the child has exited":
    let bin = requireBin("true")
    var sess = spawnPty(bin, [], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    waitForExitWithoutReaping(sess.pid)
    check (not isAlive(sess))
    check sess.exitCode() == some(0)

  test "exitCode alone reports the child's exit status once it exits":
    let shellBin = requireBin("sh")
    var sess = spawnPty(shellBin, ["-c", "exit 3"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    waitForExitWithoutReaping(sess.pid)
    check sess.exitCode() == some(3)

  test "sendSignal raises PtyError for an invalid signal number":
    let bin = requireBin("sleep")
    var sess = spawnPty(bin, ["30"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    defer: terminate(sess)
    expect PtyError:
      sendSignal(sess, cint(9999))
    check isAlive(sess)

  test "close() hangs up a running child, reaps it and closes the master":
    let bin = requireBin("sleep")
    var sess = spawnPty(bin, ["30"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    let pid = sess.pid
    let fd = fileDescriptor(sess)
    check fd == sess.master.fd
    check fd > 2
    close(sess)
    # Reaped: the PID no longer names any process, not even a zombie.
    check kill(pid, 0) == -1
    check errno == ESRCH
    check fcntl(fd, F_GETFD) == -1
    check (not isOpen(sess.master))
    check sess.exitCode() == some(-int(SIGHUP))
