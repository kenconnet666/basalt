"""basalt lsp 打开文件会不会出事：照编辑器的做法打开、把它一打开就问的都问一遍，服务退了（崩溃）、超时、报了诊断的都列出来。

    python tools/check/lsp_open.py C:/code/basalt-ui                       # 整个仓库的 .bsl（git 管着的），一批 25 个
    python tools/check/lsp_open.py C:/code/basalt-ui kit/input/choice.bsl  # 只开这几个
    python tools/check/lsp_open.py C:/code/basalt-ui --exe build/win-debug/basalt-r278.exe --batch 40

比 lsp_coverage.py 粗得多也快得多（三个仓库 350 个文件一两分钟）：它只管“打开会不会崩、有没有误报”。
2026-12-23 加的：界面库的 kit/input/choice.bsl 一打开语言服务就栈溢出（给泛型造占位实例时才走到的路，命令行 check 查不出来），
CLion 里显示“已终止”。改了检查器、语言服务以后拿别的仓库扫一遍。std 从哪来照环境变量 BASALT_HOME（查别的仓库时指到装着的那份）。
"""
import argparse
import json
import os
import pathlib
import subprocess
import sys
import threading
import time

ASKS = [  # 编辑器打开一个文件后会问的（没实现的方法回错误，不算出事）
    ("textDocument/semanticTokens/full", None),
    ("textDocument/documentSymbol", None),
    ("textDocument/inlayHint", "range"),
    ("textDocument/foldingRange", None),
    ("textDocument/documentHighlight", "position"),
    ("textDocument/hover", "position"),
    ("textDocument/codeAction", "action"),
]


def open_files(exe, root, files, timeout):
    """起一个服务打开 files；返回 (出了什么事或 None, 诊断的行)"""
    p = subprocess.Popen([exe, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=root)
    err = []
    threading.Thread(target=lambda: [err.append(line) for line in p.stderr], daemon=True).start()
    killer = threading.Timer(timeout, p.kill)
    killer.start()

    def send(m):
        b = json.dumps(m).encode()
        p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b)
        p.stdin.flush()

    def read():
        head = b""
        while not head.endswith(b"\r\n\r\n"):
            c = p.stdout.read(1)
            if not c:
                return None
            head += c
        n = int([x for x in head.split(b"\r\n") if x.lower().startswith(b"content-length")][0].split(b":")[1])
        return json.loads(p.stdout.read(n))

    diags, want, nid = [], {}, 10
    began = time.time()
    try:
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
              "params": {"processId": os.getpid(), "rootUri": "file:///" + root.replace("\\", "/"), "capabilities": {}}})
        if read() is None:
            return "can't start", diags
        send({"jsonrpc": "2.0", "method": "initialized", "params": {}})
        for f in files:
            text = open(os.path.join(root, f), encoding="utf8").read()
            uri = "file:///" + os.path.abspath(os.path.join(root, f)).replace("\\", "/")
            lines = text.count("\n")
            send({"jsonrpc": "2.0", "method": "textDocument/didOpen",
                  "params": {"textDocument": {"uri": uri, "languageId": "basalt", "version": 1, "text": text}}})
            whole = {"start": {"line": 0, "character": 0}, "end": {"line": lines, "character": 0}}
            for method, extra in ASKS:
                params = {"textDocument": {"uri": uri}}
                if extra == "range":
                    params["range"] = whole
                elif extra == "position":
                    params["position"] = {"line": lines // 2, "character": 8}
                elif extra == "action":
                    params.update(range=whole, context={"diagnostics": []})
                nid += 1
                want[nid] = f"{f} {method.rsplit('/', 1)[-1]}"
                send({"jsonrpc": "2.0", "id": nid, "method": method, "params": params})
        # 问的都答了，诊断可能还在后台查：问服务查完没有，查完才算（2027-01-02：以前不等，小文件夹的整个漏掉）
        while True:
            if not want:
                nid += 1
                want[nid] = "basalt/settled"
                send({"jsonrpc": "2.0", "id": nid, "method": "basalt/settled"})
            r = read()
            if r is None:
                time.sleep(0.3)
                why = "timed out" if time.time() - began >= timeout else f"exited with {p.poll()}"
                tail = b"".join(err)[-1500:].decode("utf8", "replace")
                return f"{why}; unanswered: {list(want.values())[:3]}\n{tail}", diags
            if r.get("method") == "textDocument/publishDiagnostics":
                for d in r["params"]["diagnostics"][:5]:
                    name = r["params"]["uri"].rsplit("/", 1)[-1]
                    diags.append(f"{name}:{d['range']['start']['line'] + 1}: {d.get('code')} {d['message'][:100]}")
            if want.pop(r.get("id"), None) == "basalt/settled":
                if r.get("result") is not False:  # 老的服务不认得这一问，回的是错误
                    break
                time.sleep(0.05)
        send({"jsonrpc": "2.0", "id": 3, "method": "shutdown"})
        send({"jsonrpc": "2.0", "method": "exit"})
        return None, diags
    except OSError as e:
        return f"pipe broke: {e}", diags
    finally:
        killer.cancel()
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("root")
    ap.add_argument("files", nargs="*")
    ap.add_argument("--exe", default=os.path.join(os.path.dirname(__file__), "..", "..", "build", "win-debug", "basalt.exe"))
    ap.add_argument("--batch", type=int, default=25)
    ap.add_argument("--timeout", type=float, default=600)
    a = ap.parse_args()
    root, exe = os.path.abspath(a.root), os.path.abspath(a.exe)
    files = a.files
    if not files:
        out = subprocess.run(["git", "ls-files", "*.bsl"], cwd=root, capture_output=True, text=True, encoding="utf8").stdout
        files = [f for f in out.split("\n") if f and "basalt-out/" not in f and os.path.exists(os.path.join(root, f))]
        if not files:  # 不是版本库（发版预检拿的一份快照）：文件夹里的全部
            inside = [p.relative_to(root) for p in sorted(pathlib.Path(root).rglob("*.bsl"))]
            files = [p.as_posix() for p in inside if "basalt-out" not in p.parts]
    bad, noted = [], 0
    for i in range(0, len(files), a.batch):
        batch = files[i:i + a.batch]
        why, diags = open_files(exe, root, batch, a.timeout)
        for d in diags:
            noted += 1
            print("diagnostic:", d)
        if why is None:
            continue
        for f in (batch if len(batch) > 1 else []):  # 这一批里逐个找是哪个
            one, _ = open_files(exe, root, [f], a.timeout)
            if one is not None:
                bad.append(f)
                print(f"FAILED {f}: {one}")
        if len(batch) == 1 or not any(f in bad for f in batch):  # 单个都没事：一起开才出事
            bad.append(" + ".join(batch[:3]) + (" …" if len(batch) > 3 else ""))
            print(f"FAILED together: {why}")
    print(f"{root}: {len(files)} files, {len(bad)} failed, {noted} diagnostics")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
