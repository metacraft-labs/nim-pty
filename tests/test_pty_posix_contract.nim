## test_pty_posix_contract.nim — the documented POSIX contract of `openPty`,
## `spawnPty` and a session's `read` / `readBytes` / `write`.
##
##   * `openPty` returns the master first and marks both ends close-on-exec;
##     `setNonblock` makes a handle non-blocking.
##   * The child of `spawnPty` is a session leader whose controlling terminal
##     is the pty, with stdin, stdout AND stderr on it; it sees exactly the
##     `env` it is given, starts in `opts.cwd`, and exits 127 when it cannot
##     change into `opts.cwd` or execute `cmd`.
##   * `read` returns the byte count, `0` at EOF and `-1` when the timeout
##     elapses with no data; a zero timeout polls, and a positive one waits
##     its whole length (whole seconds and the sub-second remainder) for late
##     output. An empty buffer reads nothing.
##   * `write` raises `PtyError` when write(2) fails.
##
## Real ptys and real children (`sh`, `env`, `pwd`, `printf`, `sleep`), no
## mocks. POSIX only: it inspects descriptor flags through std/posix.

import std/[monotimes, os, posix, strutils, times, unittest]
import nim_pty
import test_helpers

proc drainToEof(s: var PtySession; budget: Duration): tuple[output: string;
    sawEof: bool] =
  ## Read with `read` (not `readBytes`, which folds EOF into a timeout) until
  ## it reports EOF or the budget is spent.
  let deadline = getMonoTime() + budget
  var buf = newSeq[byte](4096)
  while getMonoTime() < deadline:
    let n = read(s, buf, initDuration(milliseconds = 100))
    if n == 0:
      result.sawEof = true
      return
    if n > 0:
      result.output.add(cast[string](buf[0 ..< n]))

proc spawnDefault(cmd: string; args: openArray[string]): PtySession =
  spawnPty(cmd, args, inheritedEnv(), SpawnOptions(cols: 80, rows: 24))

suite "openPty handles":

  test "both ends are close-on-exec":
    var (m, s) = openPty()
    check (fcntl(m.fileDescriptor, F_GETFD) and FD_CLOEXEC) != 0
    check (fcntl(s.fileDescriptor, F_GETFD) and FD_CLOEXEC) != 0

  test "setNonblock makes the handle non-blocking":
    var (m, s) = openPty()
    check (fcntl(m.fileDescriptor, F_GETFL) and O_NONBLOCK) == 0
    setNonblock(m)
    require (fcntl(m.fileDescriptor, F_GETFL) and O_NONBLOCK) != 0
    # Nothing has been written, so a read now fails at once instead of
    # blocking.
    var buf: array[8, char]
    check posix.read(m.fileDescriptor, addr buf[0], buf.len) == -1
    check errno == EAGAIN

  test "the first handle is the master: the slave's output reaches it":
    var (m, s) = openPty()
    const line = "ping\n"
    check posix.write(s.fileDescriptor, cstring(line), line.len) == line.len
    # Output written on the slave goes through its line discipline (ONLCR
    # is on by default) before the master reads it. The kernel may hand the
    # line to the master in more than one piece, so read up to the newline.
    var got = ""
    var buf: array[16, char]
    while '\n' notin got and got.len < 64:
      let n = posix.read(m.fileDescriptor, addr buf[0], buf.len)
      require n > 0
      for i in 0 ..< n: got.add(buf[i])
    check got == "ping\r\n"

suite "spawnPty wires the child to the pty":

  test "the child leads a new session whose controlling terminal is the pty":
    const ready = "NIM_PTY_CTTY_OK"
    var sess = spawnDefault(requireBin("sh"),
      ["-c", "printf " & ready & " > /dev/tty; exec sleep 5"])
    defer: terminate(sess)
    # /dev/tty opens only for a process that has a controlling terminal;
    # the text arriving here shows that terminal is this pty.
    check readUntil(sess, ready, initDuration(seconds = 5)).contains(ready)
    check getsid(sess.pid) == sess.pid

  test "stderr goes to the pty":
    var sess = spawnDefault(requireBin("sh"), ["-c", "printf to-stderr >&2"])
    let (output, _) = drainToEof(sess, initDuration(seconds = 5))
    check waitExitCode(sess) == 0
    check output == "to-stderr"

  test "the child sees exactly the environment it is given":
    var sess = spawnPty(requireBin("env"), [],
      [("NIM_PTY_A", "1"), ("NIM_PTY_B", "two words")],
      SpawnOptions(cols: 80, rows: 24))
    let (output, _) = drainToEof(sess, initDuration(seconds = 5))
    check waitExitCode(sess) == 0
    var lines: seq[string] = @[]
    for line in output.splitLines():
      let l = line.strip(leading = false, chars = {'\r'})
      if l.len > 0: lines.add(l)
    check lines == @["NIM_PTY_A=1", "NIM_PTY_B=two words"]

  test "opts.cwd is the child's working directory":
    let dir = getTempDir() / ("nim-pty-cwd-" & $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    var sess = spawnPty(requireBin("pwd"), ["-P"], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24, cwd: dir))
    let (output, _) = drainToEof(sess, initDuration(seconds = 5))
    check waitExitCode(sess) == 0
    check output.strip() == expandFilename(dir)

  test "a cwd the child cannot enter makes it exit 127":
    let missing = getTempDir() / ("nim-pty-no-such-dir-" & $getCurrentProcessId())
    require not dirExists(missing)
    var sess = spawnPty(requireBin("true"), [], inheritedEnv(),
      SpawnOptions(cols: 80, rows: 24, cwd: missing))
    check waitExitCode(sess) == 127

  test "a command that cannot be executed makes the child exit 127":
    var sess = spawnDefault("/nonexistent/nim-pty-no-such-command", [])
    check waitExitCode(sess) == 127

suite "PtySession I/O":

  test "a zero timeout polls: no output yet means -1 at once":
    var sess = spawnDefault(requireBin("sleep"), ["5"])
    defer: terminate(sess)
    var buf = newSeq[byte](64)
    check read(sess, buf, initDuration()) == -1

  test "read waits its whole timeout, seconds and remainder, for late output":
    # Each byte arrives 0.3 s after the read for it starts: a 3 s timeout
    # (whole seconds only) and a 999 ms one (sub-second remainder only) must
    # both still be waiting then.
    # Timing margin: >= 0.7 s per read (0.3 s vs 3 s / 999 ms); safe because
    # select(2) never returns before its timeout without data.
    var sess = spawnDefault(requireBin("sh"),
      ["-c", "sleep 0.3; printf a; read -r line; sleep 0.3; printf b; exec sleep 5"])
    defer: terminate(sess)
    var buf = newSeq[byte](16)
    check read(sess, buf, initDuration(seconds = 3)) == 1
    check buf[0] == byte('a')
    write(sess, cast[seq[byte]]("\n"))
    # The pty echoes the newline back (as CR LF); skip it.
    discard readUntil(sess, "\n", initDuration(seconds = 3))
    check read(sess, buf, initDuration(milliseconds = 999)) == 1
    check buf[0] == byte('b')

  test "read returns 0 at EOF once the child has exited":
    var sess = spawnDefault(requireBin("printf"), ["%s", "bye"])
    let (output, sawEof) = drainToEof(sess, initDuration(seconds = 5))
    check output == "bye"
    check sawEof
    check waitExitCode(sess) == 0

  test "an empty buffer reads nothing and leaves the output in place":
    var sess = spawnDefault(requireBin("printf"), ["%s", "kept"])
    var empty: seq[byte] = @[]
    check read(sess, empty, initDuration(seconds = 1)) == 0
    check readBytes(sess, 0, initDuration(seconds = 1)).len == 0
    check readBytes(sess, -1, initDuration(seconds = 1)).len == 0
    let (output, _) = drainToEof(sess, initDuration(seconds = 5))
    check output == "kept"
    check waitExitCode(sess) == 0

  test "write raises PtyError when the master cannot take the data":
    # The child never reads, so a non-blocking master fills up and write(2)
    # fails with EAGAIN part-way through the payload. Raw mode: a canonical
    # slave may instead drop input past its line limit without blocking the
    # writer (macOS does), and with echo off the child's exit never waits on
    # unread output.
    const ready = "NIM_PTY_RAW_READY"
    var sess = spawnDefault(requireBin("sh"),
      ["-c", "stty raw -echo && printf " & ready & " && exec sleep 5"])
    defer: terminate(sess)
    require readUntil(sess, ready, initDuration(seconds = 5)).contains(ready)
    setNonblock(sess.master)
    let payload = newSeq[byte](1 shl 20)
    expect PtyError:
      write(sess, payload)
