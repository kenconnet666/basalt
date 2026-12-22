"""basalt mcp 的转接（selfhost/driver/daemon/mcp_relay.bsl）：编译器中途换了新的、自己崩了，客户端不重连照用。

用法：python tools/check/mcp_relay.py <basalt 小客户端> <basalt-core>（只在临时目录里换、只结束自己起的进程）
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def children(pid):
    """basalt-core 的进程号：转接层的子进程"""
    if os.name == "nt":
        out = subprocess.run(["powershell", "-NoProfile", "-Command",
                              f"(Get-CimInstance Win32_Process -Filter 'ParentProcessId={pid} and Name like \"basalt-core%\"').ProcessId"],
                             capture_output=True, text=True).stdout
    else:
        out = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout
    return [int(x) for x in out.split()]


def main(client, core):
    suffix = ".exe" if os.name == "nt" else ""
    with tempfile.TemporaryDirectory(prefix="basalt-relay-", ignore_cleanup_errors=True) as root:
        root = Path(root)
        shutil.copy2(client, root / f"basalt{suffix}")
        inner = root / f"basalt-core{suffix}"
        shutil.copy2(core, inner)
        for x in Path(core).parent.glob("mimalloc*.dll"):
            shutil.copy2(x, root / x.name)
        p = subprocess.Popen([root / f"basalt{suffix}", "mcp"], cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             text=True, encoding="utf-8")

        def ask(id, method, params=None):
            send({"jsonrpc": "2.0", "id": id, "method": method, "params": params or {}})
            answer = json.loads(p.stdout.readline())
            assert answer.get("id") == id, answer
            return answer

        def send(x):
            p.stdin.write(json.dumps(x) + "\n")
            p.stdin.flush()

        hello = {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "check", "version": "1"}}
        assert "result" in ask(1, "initialize", hello)
        send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        assert len(ask(2, "tools/list")["result"]["tools"]) > 10
        first = children(p.pid)
        assert len(first) == 1, first
        assert "result" in ask(3, "tools/list") and children(p.pid) == first, "restarted though nothing changed"

        old = root / "basalt-core.old"
        inner.rename(old)  # 同 build.ps1：在跑的改名，放上新的
        assert "result" in ask(4, "tools/list") and children(p.pid) == first, "no new compiler yet: keep the old one"
        shutil.copy2(core, inner)
        os.utime(inner)
        assert len(ask("five", "tools/list")["result"]["tools"]) > 10
        second = children(p.pid)
        assert len(second) == 1 and second != first, (first, second)

        if os.name == "nt":
            subprocess.run(["taskkill", "/f", "/pid", str(second[0])], capture_output=True)
        else:
            os.kill(second[0], 9)
        answer = ask(6, "tools/list")  # 刚好撞上的回错误，下一次就是新起的
        if "error" in answer:
            answer = ask(7, "tools/list")
        assert "result" in answer, answer
        assert children(p.pid) not in (first, second)
        p.stdin.close()
        assert p.wait(30) == 0
    print("mcp relay: swapped a rebuilt compiler and restarted a crashed one without reconnecting")


main(sys.argv[1], sys.argv[2])
