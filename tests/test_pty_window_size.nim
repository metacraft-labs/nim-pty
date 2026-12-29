## test_pty_window_size.nim — L1 mandatory test.
##
## setWindowSize(p, 100, 40) triggers SIGWINCH in child; child's `stty size`
## reports `40 100`. We use `stty size` as the introspection helper because
## it's universally available and prints "<rows> <cols>".

import std/[monotimes, options, os, strutils, unittest]
import nim_pty
import test_helpers
# `initDuration` from std/times is re-exported by nim_pty.
when not defined(windows):
  import std/posix
when defined(macosx):
  import std/[osproc, streams]

const hangBound = initDuration(seconds = 30)
  ## A bound against a hang, not a speed requirement: a program's start falls
  ## inside it (three of them in the last case), and under a recorder or on a
  ## loaded host each can take seconds.

suite "L1: window size round trip":

  test "stty size reports configured dimensions":
    let bin = requireBin("stty")
    var sess = spawnPty(bin, ["size"], inheritedEnv(),
      SpawnOptions(cols: 100, rows: 40))
    let output = readAllAvailable(sess, hangBound)
    let exit = waitExitCode(sess)
    check exit == 0
    var clean = output
    clean.removeSuffix({'\r', '\n', ' '})
    # `stty size` prints "<rows> <cols>"
    let parts = clean.splitWhitespace()
    check parts.len == 2
    check parts[0] == "40"
    check parts[1] == "100"

  test "default 80x24":
    let bin = requireBin("stty")
    var sess = spawnPty(bin, ["size"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24))
    let output = readAllAvailable(sess, hangBound)
    discard waitExitCode(sess)
    var clean = output
    clean.removeSuffix({'\r', '\n', ' '})
    check clean.contains("24")
    check clean.contains("80")

  test "setWindowSize on a running session updates the live size":
    # No mock: a real shell/stty and actual PTY stdin establish ordering.
    # Disable real terminal echo so only the two exact geometry lines appear.
    let shellBin = requireBin("sh")
    let deadline = getMonoTime() + hangBound
    var sess = spawnPty(shellBin,
      ["-c", "stty -echo; stty size; IFS= read -r marker; [ \"$marker\" = resized ] || exit 7; exec stty size"],
      inheritedEnv(), SpawnOptions(cols: 80, rows: 24))
    try:
      var pending = ""
      proc nextLine(): string =
        while '\n' notin pending:
          doAssert getMonoTime() < deadline, "PTY resize transaction exceeded its 30-second bound"
          let remaining = deadline - getMonoTime()
          let slice = min(remaining, initDuration(milliseconds = 50))
          let chunk = readBytes(sess, 4096, slice)
          pending.add(cast[string](chunk))
        let ending = pending.find('\n')
        result = pending[0 ..< ending]
        result.removeSuffix('\r')
        pending = pending[ending + 1 .. ^1]
      doAssert nextLine() == "24 80", "initial PTY geometry must precede resize"
      setWindowSize(sess, 132, 50)
      write(sess, cast[seq[byte]]("resized\n"))
      let observedResize = nextLine()
      doAssert observedResize == "50 132", "child must observe the exact live resize; observed=" & repr(observedResize)
      while isAlive(sess):
        doAssert getMonoTime() < deadline, "child did not exit within the resize transaction"
        let remaining = deadline - getMonoTime()
        let chunk = readBytes(sess, 4096, min(remaining, initDuration(milliseconds = 50)))
        pending.add(cast[string](chunk))
      doAssert pending.len == 0, "unexpected output after the geometry protocol"
      check waitExitCode(sess) == 0
    finally:
      try:
        terminate(sess)
      finally:
        close(sess)

# ---------------------------------------------------------------------------
# Spawn-time geometry. The child reports its own size with `stty size`, which
# prints "<rows> <cols>". A spawn that never ran the child leaves empty
# output, so these checks fail both when the size is wrong and when the
# child was never started.
# ---------------------------------------------------------------------------

const maxTerminalDim = 65535
  ## Largest value `setWindowSize` accepts: `high(cushort)` of `struct winsize`.

proc parseSttySize(output: string): tuple[rows, cols: int] =
  var clean = output
  clean.removeSuffix({'\r', '\n', ' '})
  let parts = clean.splitWhitespace()
  doAssert parts.len == 2,
    "child must report its size as two numbers from `stty size`; got: " & repr(output)
  result = (rows: parseInt(parts[0]), cols: parseInt(parts[1]))

proc childReportedSize(opts: SpawnOptions): tuple[rows, cols: int] =
  let bin = requireBin("stty")
  var sess = spawnPty(bin, ["size"], inheritedEnv(), opts)
  try:
    let deadline = getMonoTime() + hangBound
    let output = readAllAvailable(sess, hangBound)
    # `waitExitCode` has no limit; a child that hangs must not hold the suite.
    while isAlive(sess) and getMonoTime() < deadline:
      sleep(10)
    let exit = exitCode(sess)
    doAssert exit == some(0), "stty size must exit 0; got " & $exit
    result = parseSttySize(output)
  finally:
    terminate(sess)
    close(sess)

proc currentOpenFdCount(): int =
  ## Open descriptors of this process. Linux uses /proc/self/fd; macOS uses
  ## /dev/fd. Both are readable without special rights, including as root.
  when defined(linux):
    result = countOpenFds()
  elif defined(macosx):
    const fdDir = "/dev/fd"
    if not dirExists(fdDir):
      return -1
    var n = 0
    for _, _ in walkDir(fdDir):
      inc n
    result = n
  else:
    result = -1

proc liveChildPids(): seq[int] =
  ## PIDs of this process's children. Used to prove a refused spawn started
  ## none. Linux walks /proc; macOS asks `ps`, which a normal user may run.
  result = @[]
  when defined(linux):
    let selfPid = $getpid()
    for kind, path in walkDir("/proc"):
      if kind != pcDir:
        continue
      let name = path.extractFilename
      if name.len == 0 or name[0] notin {'0' .. '9'}:
        continue
      let statPath = path / "stat"
      if not fileExists(statPath):
        continue
      var statLine = ""
      try:
        statLine = readFile(statPath)
      except CatchableError:
        continue
      let closeParen = statLine.rfind(')')
      if closeParen < 0:
        continue
      let fields = statLine[closeParen + 1 .. ^1].splitWhitespace()
      # After "pid (comm)": state, ppid, ...
      if fields.len >= 2 and fields[1] == selfPid:
        try:
          result.add(parseInt(name))
        except CatchableError:
          discard
  elif defined(macosx):
    let selfPid = $getpid()
    var psOut = ""
    var psPid = ""
    try:
      let ps = startProcess("ps", args = ["-A", "-o", "pid=", "-o", "ppid="],
        options = {poUsePath, poStdErrToStdOut})
      defer: ps.close()
      psPid = $ps.processID
      psOut = ps.outputStream.readAll()
      discard ps.waitForExit()
    except CatchableError:
      return
    for line in psOut.splitLines():
      let parts = line.splitWhitespace()
      # `ps` lists itself, as a child of this process.
      if parts.len >= 2 and parts[1] == selfPid and parts[0] != psPid:
        try:
          result.add(parseInt(parts[0]))
        except CatchableError:
          discard

proc reapPid(pid: int) =
  when not defined(windows):
    var status: cint
    discard kill(Pid(pid), SIGKILL)
    discard waitpid(Pid(pid), status, cint(0))

proc setWindowSizeError(cols, rows: int): string =
  ## Message `setWindowSize` raises for this size, or "" if it accepts it.
  var pair = openPty()
  try:
    try:
      setWindowSize(pair.master, cols, rows)
      result = ""
    except PtyError as e:
      result = e.msg
  finally:
    close(pair.master)
    close(pair.slave)

template checkSpawnRefusesSize(opts: SpawnOptions; cols, rows: int) =
  ## `spawnPty` must raise the same `PtyError` as `setWindowSize`, start no
  ## child, and leave the open-descriptor count from growing. A template so
  ## `check` belongs to the calling test.
  let expected = setWindowSizeError(cols, rows)
  check expected.len > 0
  check expected.contains("out of range")

  let childrenBefore = liveChildPids()
  let fdsBefore = currentOpenFdCount()

  var raised = false
  var spawned = false
  var spawnMsg = ""
  try:
    let sleepBin = requireBin("sleep")
    var sess = spawnPty(sleepBin, ["30"], inheritedEnv(), opts)
    spawned = true
    terminate(sess)
    close(sess)
  except PtyError as e:
    raised = true
    spawnMsg = e.msg

  check raised
  check (not spawned)
  check spawnMsg == expected

  let childrenAfter = liveChildPids()
  var leaked: seq[int] = @[]
  for pid in childrenAfter:
    if pid notin childrenBefore:
      leaked.add(pid)
  checkpoint "children started by refused spawn: " & $leaked
  check leaked.len == 0
  for pid in leaked:
    reapPid(pid)

  if fdsBefore < 0:
    checkpoint "open-descriptor count is unavailable on this platform; skipped that check"
  else:
    let fdsAfter = currentOpenFdCount()
    checkpoint "open descriptors before=" & $fdsBefore & " after=" & $fdsAfter
    check fdsAfter <= fdsBefore

suite "spawn window size defaults and refusal":

  test "only cwd set: child sees 80 by 24":
    when defined(windows):
      skip()
    else:
      let size = childReportedSize(SpawnOptions(cwd: getTempDir()))
      check size.rows == 24
      check size.cols == 80

  test "only cols set: omitted rows is 24":
    when defined(windows):
      skip()
    else:
      let size = childReportedSize(SpawnOptions(cols: 100))
      check size.rows == 24
      check size.cols == 100

  test "only rows set: omitted cols is 80":
    when defined(windows):
      skip()
    else:
      let size = childReportedSize(SpawnOptions(rows: 40))
      check size.rows == 40
      check size.cols == 80

  test "an explicit 0 means the default, each for itself":
    when defined(windows):
      skip()
    else:
      check childReportedSize(SpawnOptions(cols: 0, rows: 0)) == (rows: 24, cols: 80)
      check childReportedSize(SpawnOptions(cols: 0, rows: 40)) == (rows: 40, cols: 80)
      check childReportedSize(SpawnOptions(cols: 100, rows: 0)) == (rows: 24, cols: 100)

  test "both cols and rows set: child sees those values":
    when defined(windows):
      skip()
    else:
      let size = childReportedSize(SpawnOptions(cols: 100, rows: 40))
      check size.rows == 40
      check size.cols == 100

  test "1 by 1 is installed as requested":
    when defined(windows):
      skip()
    else:
      let size = childReportedSize(SpawnOptions(cols: 1, rows: 1))
      check size.rows == 1
      check size.cols == 1

  test "largest valid size is installed as requested":
    when defined(windows):
      skip()
    else:
      let size = childReportedSize(
        SpawnOptions(cols: maxTerminalDim, rows: maxTerminalDim))
      check size.rows == maxTerminalDim
      check size.cols == maxTerminalDim

  test "one above the largest valid size is refused before a child starts":
    when defined(windows):
      skip()
    else:
      checkSpawnRefusesSize(
        SpawnOptions(cols: maxTerminalDim + 1, rows: 24),
        maxTerminalDim + 1, 24)

  test "a negative size is refused before a child starts":
    when defined(windows):
      skip()
    else:
      checkSpawnRefusesSize(SpawnOptions(cols: -1, rows: 24), -1, 24)
