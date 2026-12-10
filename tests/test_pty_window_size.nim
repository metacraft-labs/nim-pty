## test_pty_window_size.nim — L1 mandatory test.
##
## setWindowSize(p, 100, 40) triggers SIGWINCH in child; child's `stty size`
## reports `40 100`. We use `stty size` as the introspection helper because
## it's universally available and prints "<rows> <cols>".

import std/[monotimes, strutils, unittest]
import nim_pty
import test_helpers
# `initDuration` from std/times is re-exported by nim_pty.

suite "L1: window size round trip":

  test "stty size reports configured dimensions":
    let bin = requireBin("stty")
    var sess = spawnPty(bin, ["size"], inheritedEnv(),
      SpawnOptions(cols: 100, rows: 40))
    let output = readAllAvailable(sess, initDuration(seconds = 5))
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
    let output = readAllAvailable(sess, initDuration(seconds = 5))
    discard waitExitCode(sess)
    var clean = output
    clean.removeSuffix({'\r', '\n', ' '})
    check clean.contains("24")
    check clean.contains("80")

  test "setWindowSize on a running session updates the live size":
    # No mock: a real shell/stty and actual PTY stdin establish ordering.
    # Disable real terminal echo so only the two exact geometry lines appear.
    let shellBin = requireBin("sh")
    let deadline = getMonoTime() + initDuration(seconds = 2)
    var sess = spawnPty(shellBin,
      ["-c", "stty -echo; stty size; IFS= read -r marker; [ \"$marker\" = resized ] || exit 7; exec stty size"],
      inheritedEnv(), SpawnOptions(cols: 80, rows: 24))
    try:
      var pending = ""
      proc nextLine(): string =
        while '\n' notin pending:
          doAssert getMonoTime() < deadline, "PTY resize transaction exceeded its original two-second budget"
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

  test "spawnPty without options opens an 80x24 window":
    let bin = requireBin("stty")
    var sess = spawnPty(bin, ["size"], inheritedEnv())
    let output = readAllAvailable(sess, initDuration(seconds = 5))
    check waitExitCode(sess) == 0
    check output.strip() == "24 80"

  test "getWindowSize reads back what setWindowSize set, on both ends":
    var (m, s) = openPty()
    setWindowSize(m, 132, 43)
    check getWindowSize(m) == (cols: 132, rows: 43)
    check getWindowSize(s) == (cols: 132, rows: 43)

  test "a session reports its spawn geometry and every resize":
    let bin = requireBin("sleep")
    var sess = spawnPty(bin, ["5"], inheritedEnv(),
      SpawnOptions(cols: 100, rows: 40))
    try:
      check getWindowSize(sess) == (cols: 100, rows: 40)
      setWindowSize(sess, 120, 30)
      check getWindowSize(sess) == (cols: 120, rows: 30)
    finally:
      terminate(sess)

  test "dimensions from 0 to 65535 are accepted, others raise PtyError":
    # The kernel's winsize fields are 16-bit.
    var (m, s) = openPty()
    for (cols, rows) in [(0, 0), (65535, 65535), (0, 65535), (65535, 0)]:
      setWindowSize(m, cols, rows)
      check getWindowSize(m) == (cols: cols, rows: rows)
    setWindowSize(m, 80, 24)
    for (cols, rows) in [(-1, 24), (80, -1), (65536, 24), (80, 65536)]:
      expect PtyError:
        setWindowSize(m, cols, rows)
    # A rejected size leaves the window as it was.
    check getWindowSize(m) == (cols: 80, rows: 24)

  test "window-size calls on a closed handle raise PtyError":
    var (m, s) = openPty()
    close(m)
    expect PtyError:
      setWindowSize(m, 80, 24)
    expect PtyError:
      discard getWindowSize(m)
