## test_cli_smoke - exec the compiled CLI binary against a tiny in-test
## Unix-socket server and verify the wire protocol works end-to-end.

import std/[unittest, os, posix, osproc, json, options, strutils]

proc allocPath(): string =
  var dir = getEnv("TMPDIR")
  if dir.len == 0: dir = "/tmp"
  dir / ("term_assert_cmd_test_" & $getCurrentProcessId() & ".sock")

proc startServer(path: string): cint =
  discard unlink(cstring(path))
  let sh = posix.socket(AF_UNIX, SOCK_STREAM, 0)
  doAssert sh.cint != -1
  var addrUn: Sockaddr_un
  # sun_family is uint8 on macOS and uint16 on Linux; take the field's own
  # type so the assignment compiles on both.
  addrUn.sun_family = typeof(addrUn.sun_family)(AF_UNIX)
  copyMem(addr addrUn.sun_path[0], cstring(path), path.len)
  addrUn.sun_path[path.len] = '\0'
  doAssert bindSocket(sh, cast[ptr SockAddr](addr addrUn),
                      SockLen(sizeof(addrUn))) == 0
  doAssert listen(sh, 1) == 0
  return sh.cint

const CheckoutRoot = currentSourcePath().parentDir().parentDir()

type CompiledCli = object
  bin: string       ## the compiled CLI
  nimcache: string  ## the intermediates its compile wrote

proc isInside(path, root: string): bool =
  ## ``path`` is ``root`` or lies beneath it, compared by absolute path.
  let p = absolutePath(path).normalizedPath()
  let r = absolutePath(root).normalizedPath()
  p == r or p.startsWith(r & DirSep)

proc compileCli(): CompiledCli =
  ## Compile the CLI into a fresh directory OUTSIDE the checkout.
  ##
  ## Everything this compile writes, the binary and the nimcache, goes there.
  ## A test that writes into the working tree and reads the files back reads
  ## files that no commit records: `repro test` then refuses its certificate,
  ## because whoever checks out the tested commit cannot reproduce what the
  ## test read. Without an explicit `--nimcache:`, this checkout's
  ## `config.nims` puts the cache in `<checkout>/.nimcache`, so the flag is
  ## required here. A fresh directory per run also means a stale binary from
  ## an earlier run is never what the test exercises.
  let src = CheckoutRoot / "src"
  let workDir = getTempDir() / ("term_assert_cmd_smoke_" &
    $getCurrentProcessId())
  removeDir(workDir)
  createDir(workDir)
  result = CompiledCli(bin: workDir / "term-assert-cmd",
    nimcache: workDir / "nimcache")
  let extraPaths =
    "--path:" & quoteShell(src) &
    " --path:" & quoteShell(CheckoutRoot.parentDir() / "TermAssertClient" /
      "src")
  # Invoke the compiler that runs this test by its absolute path: a bare
  # `nim` is resolved through the shell's PATH, which a CI action env may not carry.
  let cmd = quoteShell(getCurrentCompilerExe()) &
            " c --styleCheck:usages --styleCheck:error --mm:orc " &
            "-d:release --threads:on " & extraPaths &
            " --nimcache:" & quoteShell(result.nimcache) &
            " -o:" & quoteShell(result.bin) & " " &
            quoteShell(src / "cli" / "nim_tui_test_cmd.nim")
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, "compile failed: " & output

suite "term-assert-cmd CLI smoke":
  let compiled = compileCli()

  test "the compile writes nothing inside the checkout":
    check fileExists(compiled.bin)
    check dirExists(compiled.nimcache)
    check not compiled.bin.isInside(CheckoutRoot)
    check not compiled.nimcache.isInside(CheckoutRoot)

  test "screenshot command":
    let cli = compiled.bin
    let path = allocPath()
    let lfd = startServer(path)
    defer:
      discard posix.close(lfd)
      discard unlink(cstring(path))

    # Spawn the CLI in the background; have the server accept and reply.
    let cmd = cli & " --uri " & path & " --cmd 'screenshot:hello'"
    var p = startProcess("/bin/sh", args = ["-c", cmd], options = {})
    defer: p.close()

    var addrUn: Sockaddr_un
    var alen = SockLen(sizeof(addrUn))
    let sh = posix.accept(SocketHandle(lfd),
                          cast[ptr SockAddr](addr addrUn), addr alen)
    doAssert sh.cint != -1
    let cfd = sh.cint
    defer: discard posix.close(cfd)

    # Read one line from the client.
    var line = ""
    while true:
      var ch: char
      let n = posix.read(cfd, addr ch, 1)
      if n <= 0: break
      if ch == '\n': break
      line.add ch
    let parsed = parseJson(line)
    check parsed.kind == JObject
    check parsed["cmd"].getStr() == "screenshot"
    check parsed["label"].getStr() == "hello"

    # Reply ok.
    let reply = "{\"ok\":true}\n"
    discard posix.write(cfd, unsafeAddr reply[0], reply.len)

    let exitCode = p.waitForExit()
    check exitCode == 0

  # The compile's directory is this run's alone; nothing reads it afterwards.
  removeDir(compiled.bin.parentDir())
