## test_pty_no_child_signals.nim — a session without a child never signals
## or reaps by a pid <= 0.
##
## A default-initialised `PtySession` has `pid == 0` and `state == esRunning`.
## kill(2) with pid 0 signals every process in the caller's process group,
## and pid -1 every process the caller may signal; waitpid(2) with pid 0 or
## -1 reaps any child of the caller. So every call that signals or reaps must
## treat pid <= 0 as "no child", as the destructor does.
##
## `pid_call_recorder` records the pid of every kill/waitpid call the backend
## makes, forwards pid > 0 to libc and refuses pid <= 0, so a regression is
## reported as a recorded call instead of signalling the test runner.
## POSIX only.

import std/[posix, unittest]
import nim_pty
import test_helpers
import pid_call_recorder

proc exerciseSession(s: var PtySession) =
  ## Every public call that signals or reaps the session's child.
  sendSignal(s, SIGTERM)
  sendSignal(s, SIGKILL)
  terminate(s)
  discard isAlive(s)
  discard exitCode(s)
  discard waitExitCode(s)
  close(s)

template alone(sessionPid: Pid; label: string; body: untyped) =
  ## Runs `body` on a fresh session without a child (`sess`) and checks it
  ## made no kill or waitpid call by pid <= 0. A template, so `check` runs
  ## inside the calling test.
  block:
    var sess {.inject.} = PtySession(pid: sessionPid, state: esRunning)
    resetPidCalls()
    body
    let bad = nonPositivePidCalls()
    checkpoint label & " (pid " & $sessionPid &
      "): kill/waitpid calls with pid <= 0: " & $bad
    check bad.len == 0

template checkEachCallAlone(sessionPid: Pid) =
  ## Every public call that signals or reaps, each on its own fresh session.
  ## In `exerciseSession` the first reaping call marks the session reaped,
  ## which would hide a kill or waitpid by pid <= 0 in any call after it.
  alone(sessionPid, "sendSignal"): sendSignal(sess, SIGTERM)
  alone(sessionPid, "terminate"): terminate(sess)
  alone(sessionPid, "isAlive"): discard isAlive(sess)
  alone(sessionPid, "exitCode"): discard exitCode(sess)
  alone(sessionPid, "waitExitCode"): discard waitExitCode(sess)
  alone(sessionPid, "close"): close(sess)

suite "a session without a child signals and reaps nothing":

  test "the recorder sees the backend's kill and waitpid (positive control)":
    # Without this, a recorder that is not linked in would pass every other
    # test here.
    let bin = requireBin("sleep")
    var sess = spawnPty(bin, ["10"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    resetPidCalls()
    sendSignal(sess, SIGTERM)
    let exit = waitExitCode(sess)
    check exit == -int(SIGTERM)
    let calls = pidCalls()
    check ("kill", int(sess.pid)) in calls
    check ("waitpid", int(sess.pid)) in calls
    check nonPositivePidCalls().len == 0

  test "default-initialised session (pid 0)":
    var sess: PtySession
    resetPidCalls()
    exerciseSession(sess)
    let bad = nonPositivePidCalls()
    checkpoint "kill/waitpid calls with pid <= 0: " & $bad
    check bad.len == 0
    check not isAlive(sess)

  test "session with a negative pid (pid -1)":
    var sess = PtySession(pid: Pid(-1), state: esRunning)
    resetPidCalls()
    exerciseSession(sess)
    let bad = nonPositivePidCalls()
    checkpoint "kill/waitpid calls with pid <= 0: " & $bad
    check bad.len == 0
    check not isAlive(sess)

  test "each signalling or reaping call on its own session without a child":
    checkEachCallAlone(Pid(0))
    checkEachCallAlone(Pid(-1))

  test "destroying a session without a child signals and reaps nothing":
    # The destructor runs when its block ends, after any check inside the
    # block, so the recorder is read after both blocks.
    resetPidCalls()
    block:
      var sess: PtySession
      check sess.pid == Pid(0)
    block:
      var sess = PtySession(pid: Pid(-1), state: esRunning)
      check sess.pid == Pid(-1)
    let bad = nonPositivePidCalls()
    checkpoint "kill/waitpid calls with pid <= 0: " & $bad
    check bad.len == 0
