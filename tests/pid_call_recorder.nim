## pid_call_recorder.nim — records the pid argument of every kill(2) and
## waitpid(2) call made by the test binary that imports this module.
##
## This module defines the C symbols `kill` and `waitpid`. Calls to them from
## any object linked into the same executable (in particular the nim-pty
## backend) bind to these definitions at link time, ahead of libc's. Each call
## is recorded, then:
##
##   * pid > 0 is forwarded to the real libc function, so sessions with a real
##     child run against the real stack, unchanged.
##   * pid <= 0 is NOT forwarded. kill(0, sig) signals the caller's whole
##     process group and kill(-1, sig) every process the caller may signal;
##     waitpid(0, ...) and waitpid(-1, ...) reap unrelated children. A test
##     that checks the backend never makes such a call must not let one
##     through when it fails. The call reports success for kill and ECHILD
##     for waitpid, which is what the backend sees when it has no child.
##
## It is a separate module (its own C translation unit) so that no system
## header declaring `kill` or `waitpid` is included next to the definitions.
## POSIX only.

import std/posix

when defined(linux):
  # dlsym lives in libdl before glibc 2.34; harmless afterwards.
  {.passl: "-ldl".}

type
  PidCall* = tuple[fn: string, pid: int]

  KillFn = proc (pid: Pid; sig: cint): cint {.cdecl, gcsafe, raises: [].}
  WaitpidFn = proc (pid: Pid; status: ptr cint; options: cint): Pid
    {.cdecl, gcsafe, raises: [].}

  CallKind = enum
    ckKill, ckWaitpid

const maxCalls = 1024

var
  callKinds: array[maxCalls, CallKind]
  callPids: array[maxCalls, int32]
  callCount: int
  realKill: KillFn
  realWaitpid: WaitpidFn

proc cDlsym(handle: pointer; name: cstring): pointer
  {.importc: "dlsym", header: "<dlfcn.h>".}

# RTLD_NEXT is `((void *) -1)` on both glibc and macOS; glibc only declares
# it under _GNU_SOURCE, so the value is spelled out here. The cast is the
# FFI boundary: an integer sentinel the C API defines as a pointer.
let rtldNext = cast[pointer](-1)

proc record(kind: CallKind; pid: Pid) {.gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    if callCount < maxCalls:
      callKinds[callCount] = kind
      callPids[callCount] = int32(pid)
    inc callCount

proc recordingKill(pid: Pid; sig: cint): cint
    {.exportc: "kill", cdecl, gcsafe, raises: [].} =
  record(ckKill, pid)
  if pid <= 0:
    return 0
  {.cast(gcsafe).}:
    if realKill == nil:
      # FFI boundary: dlsym returns the libc function as an untyped pointer.
      realKill = cast[KillFn](cDlsym(rtldNext, "kill"))
    result = realKill(pid, sig)

proc recordingWaitpid(pid: Pid; status: ptr cint; options: cint): Pid
    {.exportc: "waitpid", cdecl, gcsafe, raises: [].} =
  record(ckWaitpid, pid)
  if pid <= 0:
    errno = ECHILD
    return Pid(-1)
  {.cast(gcsafe).}:
    if realWaitpid == nil:
      # FFI boundary: dlsym returns the libc function as an untyped pointer.
      realWaitpid = cast[WaitpidFn](cDlsym(rtldNext, "waitpid"))
    result = realWaitpid(pid, status, options)

proc resetPidCalls*() =
  callCount = 0

proc pidCalls*(): seq[PidCall] =
  ## Every recorded call since the last `resetPidCalls`, oldest first.
  for i in 0 ..< min(callCount, maxCalls):
    let fn = if callKinds[i] == ckKill: "kill" else: "waitpid"
    result.add((fn, int(callPids[i])))

proc nonPositivePidCalls*(): seq[PidCall] =
  ## The recorded calls whose pid would address a process group or every
  ## process rather than one child.
  for c in pidCalls():
    if c.pid <= 0:
      result.add(c)
