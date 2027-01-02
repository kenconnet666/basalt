"""窗口程序（没有终端）出错时弹的框：在另一个看不见的桌面上起它，读框里的字、替人按掉，再看存下来的报告。

    python -X utf8 tools/check/crash_box.py <basalt.exe>                         编一个会出错的窗口程序，几种出法都核对一遍
    python -X utf8 tools/check/crash_box.py --run <编好的窗口程序.exe> [参数…]   看一个现成的程序

框弹在自己造的桌面上（CreateDesktop），不会出现在你的屏幕上。
"""
import ctypes as C, ctypes.wintypes as W, os, subprocess, sys, tempfile, time

u, k = C.WinDLL("user32", use_last_error=True), C.WinDLL("kernel32", use_last_error=True)
u.CreateDesktopW.restype = C.c_void_p
u.CreateDesktopW.argtypes = [W.LPCWSTR, C.c_void_p, C.c_void_p, W.DWORD, W.DWORD, C.c_void_p]
Proc = C.WINFUNCTYPE(W.BOOL, W.HWND, W.LPARAM)
u.EnumDesktopWindows.argtypes = [C.c_void_p, Proc, W.LPARAM]
u.SendMessageW.argtypes = [W.HWND, W.UINT, W.WPARAM, C.c_void_p]


class Start(C.Structure):
    _fields_ = [("cb", W.DWORD), ("r", W.LPWSTR), ("desktop", W.LPWSTR), ("title", W.LPWSTR)] + [(f"n{i}", W.DWORD) for i in range(8)] + [
        ("show", W.WORD), ("cr", W.WORD), ("r2", C.c_void_p), ("i", C.c_void_p), ("o", C.c_void_p), ("e", C.c_void_p)]


class Made(C.Structure):
    _fields_ = [("process", W.HANDLE), ("thread", W.HANDLE), ("pid", W.DWORD), ("tid", W.DWORD)]


def text_of(h):
    buf = C.create_unicode_buffer(8192)
    u.SendMessageW(h, 0x000D, 8192, buf)  # WM_GETTEXT
    return buf.value


def run(exe, args):
    """起它、等它弹框或者结束；给 (框里的字或者 None, 退出码, 存下来的报告或者 None)"""
    name = f"basalt-crash-box-{os.getpid()}"
    desk = u.CreateDesktopW(name, None, None, 0, 0x10000000, None)
    exe = os.path.abspath(exe)
    saved = os.path.join(tempfile.gettempdir(), os.path.splitext(os.path.basename(exe))[0] + "-crash.txt")
    if os.path.exists(saved): os.remove(saved)
    start, made = Start(cb=C.sizeof(Start), desktop=name), Made()
    line = C.create_unicode_buffer(" ".join(f'"{x}"' for x in [exe, *args]))
    if not k.CreateProcessW(exe, line, None, None, False, 0x8, None, None, C.byref(start), C.byref(made)):  # DETACHED_PROCESS
        sys.exit(f"cannot start it: {C.get_last_error()}")
    seen = None
    for _ in range(300):
        if k.WaitForSingleObject(made.process, 50) == 0: break
        found = []

        def visit(h, _):
            cls, pid = C.create_unicode_buffer(64), W.DWORD()
            u.GetClassNameW(h, cls, 64)
            u.GetWindowThreadProcessId(h, C.byref(pid))
            if cls.value == "#32770" and pid.value == made.pid: found.append(h)
            return True

        u.EnumDesktopWindows(desk, Proc(visit), 0)
        if not found: continue
        kids = []
        u.EnumChildWindows(found[0], Proc(lambda h, _: kids.append(text_of(h)) or True), 0)
        said = "\n".join(x for x in kids if len(x) > 8)
        if not said and k.WaitForSingleObject(made.process, 0) != 0:  # 窗口有了、里面的字还没建好（机器忙时撞到过）：再看
            continue
        seen = text_of(found[0]) + ": " + said
        u.PostMessageW(found[0], 0x0010, 0, 0)  # WM_CLOSE
        k.WaitForSingleObject(made.process, 5000)
        break
    code = W.DWORD()
    k.GetExitCodeProcess(made.process, C.byref(code))
    if code.value == 259:
        k.TerminateProcess(made.process, 1)
        sys.exit("it is still running after 15 s")
    report = None
    if os.path.exists(saved):
        report = open(saved, encoding="utf-8").read()
        os.remove(saved)
    return seen, code.value, report


if sys.argv[1] == "--run":
    box, code, report = run(sys.argv[2], sys.argv[3:])
    print(f"box: {box}\nexit: {code}\n{report or 'nothing saved'}")
    sys.exit()

program = """import std.io.process;
import std.heap;

pub fn main() !void {
    var args = try process.args(heap.gpa());
    defer args.deinit(heap.gpa());
    const how = args.list[1];
    if (how == "error") return error.no_such_thing;
    if (how == "crash") { const p = #ptr_from_int(*i32, 16); p.* = 3; }
    if (how == "panic") #panic("the fuse blew");
}
"""
want = {
    "panic": ("panic: the fuse blew", 101, "stack trace:"),
    "crash": ("crash: access violation writing address 0x10", 102, "stack trace:"),
    "error": ("error.no_such_thing", 1, "error.no_such_thing"),
    "fine": (None, 0, None),
}
bad = 0
with tempfile.TemporaryDirectory() as folder:
    open(f"{folder}/package.jsonc", "w").write('{ "name": "boom", "app": { "window": true } }')
    open(f"{folder}/main.bsl", "w").write(program)
    r = subprocess.run([os.path.abspath(sys.argv[1]), "build", "--release", "main.bsl", "-o", "boom.exe"], cwd=folder, capture_output=True,
                       text=True, encoding="utf-8", stdin=subprocess.DEVNULL)
    if not os.path.exists(f"{folder}/boom.exe"): sys.exit(r.stdout + r.stderr)
    for how, (words, code, whole) in want.items():
        box, got, report = run(f"{folder}/boom.exe", [how])
        ok = got == code and (box is None if words is None else words in (box or "") and "boom-crash.txt" in box) and (
            report is None if whole is None else whole in (report or ""))
        print("ok  " if ok else "FAIL", how)
        if not ok: bad += 1; print(box, got, report)
print(f"{len(want) - bad} passed, {bad} failed")
sys.exit(bad != 0)
