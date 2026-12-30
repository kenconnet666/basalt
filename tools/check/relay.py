"""basalt mcp、basalt lsp 的转接（selfhost/driver/daemon/relay.bsl）：编译器中途换了新的、自己崩了，客户端不重连照用。

用法：python tools/check/relay.py <basalt 小客户端> <basalt-core>（只在临时目录里换、只结束自己起的进程）
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def children(pid):
    """basalt-core 的进程号：转接层的子进程"""
    if os.name == "nt":
        out = subprocess.run(["powershell", "-NoProfile", "-Command",
                              f"(Get-CimInstance Win32_Process -Filter 'ParentProcessId={pid} and Name like \"basalt-core%\"').ProcessId"],
                             capture_output=True, text=True).stdout
    else:
        out = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout
    return [int(x) for x in out.split()]


def step_aside(inner):
    """改名让开。刚拷过去的 exe 常被杀毒的扫描占着一小会儿（CI 的 Windows 上碰到过）：同 build.ps1 换文件，稍等再试"""
    for left in reversed(range(80)):
        try:
            return inner.rename(inner.with_suffix(f".old{time.time_ns()}"))
        except PermissionError:
            if not left:
                raise
            time.sleep(0.05)


def swap(inner, core, pid, first):
    """同 build.ps1：在跑的改名，放上新的；等转接层自己换过去"""
    step_aside(inner)
    shutil.copy2(core, inner)
    os.utime(inner)
    for _ in range(150):
        time.sleep(0.2)
        now = children(pid)
        if len(now) == 1 and now != first:
            return now
    raise RuntimeError(f"still the old compiler: {first}")


def place(root, client, core):
    suffix = ".exe" if os.name == "nt" else ""
    shutil.copy2(client, root / f"basalt{suffix}")
    inner = root / f"basalt-core{suffix}"
    shutil.copy2(core, inner)
    for x in Path(core).parent.glob("mimalloc*.dll"):
        shutil.copy2(x, root / x.name)
    return root / f"basalt{suffix}", inner


def mcp(client, core):
    with tempfile.TemporaryDirectory(prefix="basalt-relay-", ignore_cleanup_errors=True) as root:
        exe, inner = place(Path(root), client, core)
        p = subprocess.Popen([exe, "mcp"], cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")

        def send(x):
            p.stdin.write(json.dumps(x) + "\n")
            p.stdin.flush()

        def ask(id, method, params=None):
            send({"jsonrpc": "2.0", "id": id, "method": method, "params": params or {}})
            answer = json.loads(p.stdout.readline())
            assert answer.get("id") == id, answer
            return answer

        hello = {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "check", "version": "1"}}
        assert ask(1, "initialize", hello)["result"]["capabilities"]["tools"]["listChanged"] is True
        send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        assert len(ask(2, "tools/list")["result"]["tools"]) > 10
        first = children(p.pid)
        assert len(first) == 1, first
        second = swap(inner, core, p.pid, first)
        assert json.loads(p.stdout.readline())["method"] == "notifications/tools/list_changed"
        assert len(ask("five", "tools/list")["result"]["tools"]) > 10
        kill(second[0])
        for id in (6, 7):  # 刚好撞上的回错误，下一次就是新起的
            send({"jsonrpc": "2.0", "id": id, "method": "tools/list", "params": {}})
            answer = {}
            while answer.get("id") != id:
                answer = json.loads(p.stdout.readline())
            if "result" in answer:
                break
        assert "result" in answer, answer
        p.stdin.close()
        assert p.wait(30) == 0


def kill(pid):
    if os.name == "nt":
        subprocess.run(["taskkill", "/f", "/pid", str(pid)], capture_output=True)
    else:
        os.kill(pid, 9)


def lsp(client, core, twice=False):
    with tempfile.TemporaryDirectory(prefix="basalt-relay-", ignore_cleanup_errors=True) as root:
        exe, inner = place(Path(root), client, core)
        env = {**os.environ, "BASALT_HOME": str(Path(__file__).resolve().parents[2])}
        p = subprocess.Popen([exe, "lsp"], cwd=root, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)

        def send(x):
            text = json.dumps({"jsonrpc": "2.0", **x}).encode()
            p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(text) + text)
            p.stdin.flush()

        def receive():
            size = 0
            while line := p.stdout.readline().strip():
                if line.lower().startswith(b"content-length:"):
                    size = int(line.split(b":")[1])
            x = json.loads(p.stdout.read(size))
            if "id" in x and "method" in x:  # 服务器问我们的：都答应
                asked.append(x["method"])
                send({"id": x["id"], "result": None})
            return x

        def until(ok):
            while not ok(x := receive()):
                pass
            return x

        asked = []
        file = Path(root) / "a.bsl"
        file.write_text("pub fn on_disk() void {}\n", encoding="utf-8")
        uri = file.as_uri()
        watch = {"workspace": {"didChangeWatchedFiles": {"dynamicRegistration": True}}}
        send({"id": 1, "method": "initialize", "params": {"processId": None, "rootUri": None, "capabilities": watch}})
        until(lambda x: x.get("id") == 1 and "result" in x)
        send({"method": "initialized", "params": {}})
        # 编辑器里的和磁盘上的不一样：换了以后要还是编辑器里的
        text = "pub fn 没存盘() void {}\npub fn typed() void {}\n"
        send({"method": "textDocument/didOpen", "params": {"textDocument": {"uri": uri, "languageId": "basalt", "version": 3, "text": text}}})

        def names(id):
            send({"id": id, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": uri}}})
            return [s["name"] for s in until(lambda x: x.get("id") == id and "method" not in x)["result"]]

        before = names(2)
        assert "typed" in before, before
        first = children(p.pid)
        swap(inner, core, p.pid, first)
        until(lambda x: x.get("method") == "workspace/semanticTokens/refresh")
        assert names(3) == before, "the new compiler lost the unsaved text"
        assert asked.count("client/registerCapability") == 1, asked
        # 换了以后接着打字（增量的改动），然后它崩了：自己重起，交出来的那份加上之后的改动都还在
        end = {"line": 2, "character": 0}
        send({"method": "textDocument/didChange", "params": {
            "textDocument": {"uri": uri, "version": 4},
            "contentChanges": [{"range": {"start": end, "end": end}, "text": "pub fn later() void {}\n"}]}})
        after = names(5)
        assert "later" in after and "typed" in after, after
        kill(children(p.pid)[0])
        until(lambda x: x.get("method") == "window/logMessage" and "restarted" in x["params"]["message"])
        revived = names(6)
        assert revived == after, f"the restarted server lost the open documents: got {revived}, want {after}"
        if twice:  # 重起的马上又崩（一打开就崩的那种）：不没完没了地起，退出
            kill(children(p.pid)[0])
            assert p.wait(30) == 1
            return
        send({"id": 4, "method": "shutdown"})
        until(lambda x: x.get("id") == 4 and "method" not in x)
        send({"method": "exit"})
        assert p.wait(30) == 0


# 换下来的旧的卡住、关了输入也不退（2026-12-25：有个线程在 LLVM 里转不出来）：等几秒就结束它，会话照常
STUBBORN = '''
import std.io;
import std.thread;
import std.core.mem;
import std.core.time;
import std.core.collections.{List};

fn say(text: []const u8) void {
    io.print($"Content-Length: {text.len}\\r\\n\\r\\n{text}");
    io.stdout().flush() catch {};
}

pub fn main() void {
    var got = List(u8).init(mem.c_allocator());
    defer got.deinit();
    var hello = false;
    var asked = false;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = io.stdin().read(&chunk) catch 0;
        if (n == 0) break;
        got.append_slice(chunk[0..n]);
        if (!hello and got.items.contains("\\"initialize\\"")) {
            hello = true;
            say("{\\"jsonrpc\\":\\"2.0\\",\\"id\\":1,\\"result\\":{\\"capabilities\\":{}}}");
        }
        if (!asked and got.items.contains("basalt/openDocuments")) {
            asked = true;
            say("{\\"jsonrpc\\":\\"2.0\\",\\"id\\":\\"basalt-relay-documents\\",\\"result\\":[]}");
        }
    }
    thread.sleep(time.Duration.from_ms(600_000));
}
'''


def stubborn(client, core):
    with tempfile.TemporaryDirectory(prefix="basalt-relay-", ignore_cleanup_errors=True) as root:
        exe, inner = place(Path(root), client, core)
        source = Path(root) / "stubborn.bsl"
        source.write_text(STUBBORN, encoding="utf-8")
        env = {**os.environ, "BASALT_HOME": str(Path(__file__).resolve().parents[2])}
        old = Path(root) / f"stubborn{inner.suffix}"
        subprocess.run([core, "build", str(source), "-o", str(old)], env=env, check=True)
        inner.unlink()
        shutil.copy2(old, inner)
        p = subprocess.Popen([exe, "lsp"], cwd=root, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        for x in ({"id": 1, "method": "initialize", "params": {"processId": None, "rootUri": None, "capabilities": {}}},
                  {"method": "initialized", "params": {}}):
            text = json.dumps({"jsonrpc": "2.0", **x}).encode()
            p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(text) + text)
            p.stdin.flush()
        time.sleep(1)
        first = children(p.pid)
        assert len(first) == 1, first
        swap(inner, core, p.pid, first)  # 只剩新的那一个：旧的结束了
        p.stdin.close()
        p.wait(30)


client, core = (str(Path(x).resolve()) for x in sys.argv[1:3])
mcp(client, core)
print("mcp relay: swapped a rebuilt compiler, restarted a crashed one")
lsp(client, core)
print("lsp relay: swapped a rebuilt compiler, kept the unsaved text; restarted a crashed one with its documents")
lsp(client, core, twice=True)
print("lsp relay: gave up when the restarted one crashed again right away")
stubborn(client, core)
print("lsp relay: ended the replaced one that wouldn't exit")
