"""发一版：预检 → 提交 → 编 → 推送 → 装到主检出。在工作树（平时改代码的那份）里跑，主检出是旁边的 ../basalt。

    python -X utf8 tools/dev/release.py r441 basalt-out/r441.msg            提交说明写在文件里
    python -X utf8 tools/dev/release.py r441 basalt-out/r441.msg --dry      只预检，不提交、不推送
    python -X utf8 tools/dev/release.py r441 basalt-out/r441.msg --resume   预检过了、提交了，后面断在网络这类上：从编发布版接着走
    python -X utf8 tools/dev/release.py --groups                            看这次的改动会挑中哪几组

- 便宜的几步（种子、排版、文档、文档里的例子、检查）先同时跑，有一步不过就停；
- 再按改动的文件挑组，同时跑；没过的那几条当场重跑一次（机器满载时偶尔超时），两次都不过就把别的也停掉，不白等；
  上一趟没过、这次只改了用例或文档的，已经过了的组不重跑（编译器、标准库动了就全部重来）；
- 全量不在本机跑：推上去以后 GitHub 的 CI 跑（用户 2026-12-25 定：“并行并且全量交给github”）。只在本机的几个仓库 CI 够不到，
  装好以后用语言服务把它们打开一遍；
- 结尾打出 master 上最近一次 CI 的结果：红了的下一版先修。

跑着的时候别改 selfhost / std / tests / docs：提交的是整个工作树（git add -A）。
"""
import argparse, hashlib, json, os, re, shutil, subprocess, sys, threading, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MAIN = ROOT.parent / "basalt"  # 主检出：master 在它那里，编辑器和别的仓库用它编好的 basalt
BIN = ROOT / "build" / "win-debug"
OUT = ROOT / "basalt-out" / "release"
FAST = BIN / "basalt-b3.exe"  # 不带 --release 的，几秒编完：预检用
AT_ONCE = 6  # 同时跑几组：每组自己也开线程，再多只会互相拖慢
WASI = Path("C:/code/refs/wasi")  # CI 的 wasm 作业用的那两份（sysroot、wasmtime）；没有就跳过那一组
NEIGHBORS = ["basalt-ui", "basalt-query", "basalt-sql-drive"]


passed_now = set()  # 这一趟里过了的组

def env(home=ROOT, **more):
    e = dict(os.environ, BASALT_DAEMON="0", BASALT_HOME=home.as_posix(), PYTHONUTF8="1")
    e.update(more)
    return e


running = set()  # 正跑着的子进程：有一步定了不过时都停掉
stopped = threading.Event()


def run(cmd, home=ROOT, cwd=ROOT, **more):
    """跑一条命令，返回（退出码, 输出）"""
    if stopped.is_set():
        return 1, "stopped"
    p = subprocess.Popen([str(c) for c in cmd], cwd=cwd, env=env(home, **more), stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    running.add(p)
    out = p.communicate()[0]
    running.discard(p)
    return p.returncode, out.decode("utf-8", "replace")


def stop_all():
    """停掉还在跑的（连它们起的子进程）"""
    stopped.set()
    for p in list(running):
        subprocess.run(["taskkill", "/F", "/T", "/PID", str(p.pid)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def git(*args, cwd=ROOT):
    code, out = run(["git", *args], cwd=cwd)
    for wait in (5, 20, 60):  # 要联网的几步：网络断一下的等一会儿再试
        if code == 0 or not any(x in out for x in ("Could not resolve host", "Connection", "timed out", "unable to access")):
            break
        time.sleep(wait)
        code, out = run(["git", *args], cwd=cwd)
    if code:
        sys.exit(f"NOT PUSHED: git {' '.join(args)}\n{out}")
    return out.strip()


def say(text):
    print(f"{time.strftime('%H:%M:%S')} {text}", flush=True)


# ---------------------------------------------------------------- 各步

def seed():
    """种子（发布的上一版）查 selfhost：master 从头编、CI 都是它编第一级，selfhost 里不能有它不认的写法"""
    code, out = run(["pwsh", "-NoProfile", "-File", "tools/toolchain/seed.ps1", "-Print"])
    if code:
        return code, out
    exe = Path(out.strip().splitlines()[-1]) / "basalt.exe"
    return run([exe, "check", "selfhost/main.bsl"], BASALT_STD=(ROOT / "std" / "core").as_posix())


def basalt(*args):
    work = lambda: run([FAST, *args])
    work.args = args
    return work


def failed_only(work, out):
    """没过的只重跑那几条：用例按名字、单元测试按所在的文件。认不出来的（崩了、编不过）、多了的整组再来"""
    args = getattr(work, "args", ("",))
    lines = [x for x in out.splitlines() if x.startswith("FAIL")]
    if args[0] == "test-cases":
        found = [re.fullmatch(r"FAIL (\S+\.bsl)", x) for x in lines]
    elif args[0] == "test":
        found = [re.fullmatch(r"FAIL .*\((.+\.bsl):\d+\)", x) for x in lines]
    else:
        found = []
    if not 0 < len(found) <= 8 or None in found:
        return work
    return basalt(args[0], *dict.fromkeys(m[1] for m in found), *(x for x in args if x.startswith("--")))


def python(*args):
    return lambda: run([sys.executable, "-X", "utf8", *args])


def debugger():
    tools = Path(os.environ["LOCALAPPDATA"]) / "basalt" / "toolchain"
    lldb = sorted(tools.glob("*/bin/lldb.exe"))[-1]
    return run([sys.executable, "-X", "utf8", "tests/debug/debug.py", FAST, lldb])


NEXT = "next-compiler"  # 旁边的仓库里只有新编译器才编得过的提交放这个分支（改了它用着的接口）：预检拿它验，装好了自动合进去


def tip(place):
    """旁边那个仓库拿哪一版来验：有 next-compiler、比检出的新，就是它"""
    code, _ = run(["git", "merge-base", "--is-ancestor", "HEAD", NEXT], cwd=place)
    return NEXT if code == 0 else "HEAD"


def land_next():
    """新编译器装好了：旁边仓库等着它的那几个提交现在合进去"""
    for name in NEIGHBORS:
        place = ROOT.parent / name
        if place.is_dir() and tip(place) == NEXT:
            code, out = run(["git", "merge", "--ff-only", NEXT], cwd=place)
            if code == 0:
                run(["git", "branch", "-d", NEXT], cwd=place)
            say(f"{name}: {NEXT} {'merged' if code == 0 else 'NOT merged: ' + out.strip()[-200:]}")


def snapshot(name, where="neighbors"):
    """旁边一个仓库提交好的那一版，拷到 basalt-out/neighbors/<名字>：发版的时候那边可以接着改。它按相对路径依赖 ../basalt，
    那里是一个指着这个工作树的联接——连同新的标准库、编译器的源码一起验，不是装着的上一版"""
    import io
    import tarfile
    place, at = ROOT.parent / name, ROOT / "basalt-out" / where
    at.mkdir(parents=True, exist_ok=True)
    if not (at / "basalt").exists():
        subprocess.run(["cmd", "/c", "mklink", "/J", str(at / "basalt"), str(ROOT)], check=True, capture_output=True)
    shutil.rmtree(at / name, ignore_errors=True)
    packed = subprocess.run(["git", "archive", tip(place)], cwd=place, check=True, capture_output=True).stdout
    with tarfile.open(fileobj=io.BytesIO(packed)) as tar:
        tar.extractall(at / name, filter="data")
    return at / name


def neighbors():
    """界面库、ORM、驱动都编得过：拿新的编译器查提交好的那一版，报出来的就是误报，或者改了它们用着的接口"""
    jobs = []
    for name in NEIGHBORS:
        if not (ROOT.parent / name).is_dir():
            continue
        place = snapshot(name)
        # 工作区：每个成员查一遍（大的先开始）；单个的包整个查
        # 两层都找：界面库的引擎在 engine/ 底下，以前只看头一层，十几个包没查过（2027-01-02）
        folders = sorted({d.parent.relative_to(place).as_posix() for deep in ("*/package.jsonc", "*/*/package.jsonc")
                          for d in place.glob(deep)},
                         key=lambda n: -sum(1 for _ in (place / n).rglob("*.bsl"))) or [None]
        jobs += [(name, f, place, None) for f in folders]
        # 有 Linux 专用文件的另按 Linux 查：本机查不到它们（2027-01-02：界面库的 dbus.linux.bsl 报假错，两版才看见）
        jobs += [(name, f, place, "x86_64-linux") for f in folders
                 if any(True for x in ("linux", "posix") for _ in (place / (f or ".")).rglob(f"*.{x}.bsl"))]

    def one(job):
        name, f, place, target = job
        # 警告不影响退出码，新加的检查点出来的都是警告：要它算数
        code, text = run([FAST, "check", *([f] if f else []), "--deny-warnings",
                          *([f"--target={target}"] if target else [])], home=ROOT, cwd=place)
        return f"-- {name} {f or ''} {target or ''}\n{text[-3000:]}" if code else ""

    with ThreadPoolExecutor(max_workers=4) as pool:
        out = "".join(pool.map(one, jobs))
    return (1 if out else 0), out


def neighbors_run():
    """界面库的测试用新编译器编出来跑：光查一遍看不出生成的代码坏了（r539：向量的溢出检查出了不合法的 IR，装好以后才发现）"""
    if not (ROOT.parent / "basalt-ui").is_dir():
        return 0, ""
    return run([FAST, "test", "dom", "kit", "view", "paint", "layout"], home=ROOT, cwd=snapshot("basalt-ui", "neighbors-run"))


def orm_run():
    """ORM 的测试也编出来跑：查询翻出来的 lambda、嵌套投影这些写法别处没有（r663～r674 编出没有体的函数，光查一遍看不出）"""
    if not (ROOT.parent / "basalt-query").is_dir():
        return 0, ""
    snapshot("basalt-sql-drive", "orm-run")
    return run([FAST, "test", "query", "sqlite"], home=ROOT, cwd=snapshot("basalt-query", "orm-run"))


def opened():
    """语言服务拿新编译器把 ORM 的文件打开一遍：装好以后的那遍（open_neighbors）用的是不带越界检查的，
    r598 着色时越界的读在那边碰巧没事，带检查的一打开就停（r601 前才发现）"""
    out = ""
    for name in ("basalt-query", "basalt-sql-drive"):
        if not (ROOT.parent / name).is_dir():
            continue
        code, text = run([sys.executable, "-X", "utf8", "tools/check/lsp_open.py", snapshot(name, "neighbors-open").as_posix(),
                          "--exe", FAST.as_posix()], home=ROOT)
        out += text[-4000:]
        if code:
            return code, out
    return 0, out


LINKED = ["std/io", "std/http", "std/mail", "std/sys", "std/thread", "std/diag", "std/jsonrpc"]  # 直接碰系统调用的


def linux():
    """给 Linux 编出标准库的测试程序，有 WSL 就在里面跑（两种事件循环各一遍）。静态链的是自己写的 libc（std/crt），
    缺一个函数 check 查不出、CI 上整个包链不上（r582 的 shutdown）"""
    out = ""
    wsl = shutil.which("wsl")
    here = ["wsl", "-d", "Debian", "--cd", "/mnt/" + ROOT.as_posix().replace(":", "", 1)[0].lower() + ROOT.as_posix()[2:], "--exec"]
    if not wsl or run([*here, "true"])[0]:
        here = None
    for p in LINKED:
        code, text = run([FAST, "build", "--tests", p, "--target=x86_64-linux", "--out-dir=basalt-out/link-linux"])
        out += text
        for how in ([[], ["env", "BASALT_NO_URING=1"]] if here and p in ("std/io", "std/http") else [[]] if here else []):
            if code == 0:
                program = f"./basalt-out/link-linux/bin/x86_64-linux-debug/{p.replace('/', '.')}_test"
                code, text = run([*here, *how, "timeout", "120", program])
                out += text
        if code:
            return code, out
    return 0, out


def debug_linux():
    """调试信息、调试器的测试在 WSL 里也跑一遍（DWARF、ELF、ptrace 那一半 Windows 上走不到）；没有 WSL、没有那份检出就跳过"""
    wsl = shutil.which("wsl")
    if not wsl or run(["wsl", "-d", "Debian", "--exec", "bash", "-c", "test -d ~/basalt-ci/.git"])[0]:
        return 0, "skipped: no WSL checkout here"
    # 刚换了种子：那边还没有这一版（八十兆，到 GitHub 慢的时候要半个多小时），不拿整版陪着等，下好了补跑
    here = subprocess.run(["wsl", "-d", "Debian", "--cd", str(ROOT), "--exec", "bash", "tools/toolchain/seed.sh", "--current"])
    if here.returncode:
        return 0, "skipped: WSL doesn't have the new seed yet: run tools/toolchain/seed.sh --download there, then tools/dev/debug_linux.sh"
    # 用 run、不用 git()：别的组先定了不过时这里也得安静地停，不能把“没推”说成是 git 的事
    index = ROOT / "basalt-out" / "ci.index"
    code, own = run(["git", "rev-parse", "--path-format=absolute", "--git-path", "index"])
    if code:
        return code, own
    shutil.copy(own.strip(), index)
    e = {**os.environ, "GIT_INDEX_FILE": index.as_posix()}
    subprocess.run(["git", "add", "-A"], cwd=ROOT, env=e, check=True, capture_output=True)
    tree = subprocess.run(["git", "write-tree"], cwd=ROOT, env=e, check=True, capture_output=True, text=True).stdout.strip()
    code, commit = run(["git", "commit-tree", tree, "-p", "HEAD", "-m", "快照：发版预检"])
    if code or run(["git", "update-ref", "refs/ci/snapshot", commit.strip()])[0]:
        return 1, commit
    here = "/mnt/" + ROOT.as_posix().replace(":", "", 1)[0].lower() + ROOT.as_posix()[2:]
    return run(["wsl", "-d", "Debian", "--exec", "bash", f"{here}/tools/dev/debug_linux.sh"])


def wasi():
    if not WASI.is_dir():
        return 0, "skipped: no wasi sysroot here"
    sysroot = next(WASI.glob("wasi-sysroot-*"))
    runner = next(WASI.glob("wasmtime-*/wasmtime.exe"))
    return run([FAST, "test-cases", "--target=wasm32-wasi", f"--runner={runner.as_posix()} run --dir=."],
               BASALT_WASI_SYSROOT=sysroot.as_posix())


def cases_32():
    """改过的运行用例按 32 位编了、在 WSL 里跑一遍：usize 是 u32 时编不过的（r697：下标写了 u64）、排法不一样的（r729：i686 的 u64
    只按 4 字节对齐，用例写死了大小），本机都跑不出来，CI 上才红"""
    names = sorted({"/".join(f.split("/")[2:4]).removesuffix(".bsl") for f in changed()
                    if f.startswith("tests/cases/run/") and f.endswith(".bsl") and (ROOT / f).is_file()})
    # 文件监视：WSL 里收不到 Windows 盘上的变化（在 Linux 自己的盘上是好的，r780 核过），CI 的 i686 那份跑它
    names = [n for n in names if n != "run/watch"]
    if not names:
        return 0, ""
    return run([FAST, "test-cases", "--target=i686-linux", "--runner=python tools/dev/in_wsl.py", *names])


# 只在 Linux 上跑的用例：本机的 test-cases 跳过它，写错了到 CI 才知道（r699：一个名字写错，十一份红）
ONLY_LINUX = [p.relative_to(ROOT).as_posix() for p in (ROOT / "tests/cases/run").rglob("*.bsl") if "// #only: linux" in p.read_text("utf-8")]

CHEAP = {
    "seed": seed,
    "fmt": basalt("fmt", "--check", "selfhost", "std"),
    "docs": python("tools/check/docs.py"),
    "snippets": python("tools/check/snippets.py", FAST.as_posix()),
    "check": basalt("check", "--deny-warnings"),
}

# 组：名字 → （哪些文件改了要跑（开头，空的是总要跑）, 怎么跑）。大的排在前面：几组一起跑时先开始
STD_REST = ["std/" + x for x in ("mail", "html", "xlsx", "image", "jsonrpc", "lsp", "markdown", "mcp", "thread", "compress", "crypto", "tls", "heap", "sys", "hooks")]
FRONT, BACK, STD = ["selfhost/front", "selfhost/syntax"], ["selfhost/llvm", "selfhost/abi", "std/diag/runtime"], ["std/"]
GROUPS = {
    "codegen": (FRONT + BACK + STD, python("tests/codegen/check.py", FAST.as_posix())),
    "translate": (["selfhost/cinterop/translate", "selfhost/driver/commands/translate.bsl", "tests/translate"],
                  python("tests/translate/check.py", FAST.as_posix())),
    "debug": (BACK + ["selfhost/link", "std/diag", "tests/debug"], debugger),
    "debug-linux": (["selfhost/llvm/debug.bsl", "std/diag", "tests/debug", "tools/dev/debug_linux.sh", "selfhost/cinterop", *ONLY_LINUX],
                    debug_linux),
    "cases-wasi": (STD + BACK, wasi),
    "cases-run": ([], basalt("test-cases", "run")),
    "cases-32bit": (["tests/cases/run/"], cases_32),
    # 本机跳过的运行用例（只在 Linux 上的、查竞争的、慢的）只查一遍：新加的警告点到它们，本机全过、CI 上才红（r779）
    "cases-elsewhere": (FRONT + STD + ["tests/cases/run/", "tools/check/elsewhere.py"], python("tools/check/elsewhere.py", FAST.as_posix())),
    "cases-release": (["selfhost/llvm", "selfhost/abi"], python("tools/check/release_cases.py", FAST.as_posix())),
    "cases-sema": ([], basalt("test-cases", "sema", "syntax", "lex")),
    # 只查不跑的用例按 macOS 也查一遍：期望在那边不一样的（r720：段名的写法），CI 上那一份标着不算数，红了看不见
    "cases-sema-mac": (FRONT + ["tests/cases/sema/"], basalt("test-cases", "sema", "--target=aarch64-macos")),
    "neighbors": (FRONT + STD, neighbors),
    "neighbors-run": (FRONT + BACK + STD, neighbors_run),
    "orm-run": (FRONT + BACK + STD, orm_run),
    "open": (FRONT + ["selfhost/ide", "std/lsp", "tools/check/lsp_open.py"], opened),
    "test-front": ([], basalt("test", "selfhost/front")),
    "test-ide": (FRONT + ["selfhost/ide", "std/lsp", "docs/syntax.md"], basalt("test", "selfhost/ide")),
    "test-core": (STD + BACK, basalt("test", "std/core")),
    "test-wasm": (["std/core"] + BACK, basalt("test", "std/core", "--target=wasm64-none")),
    "test-io": (["std/io", "std/core"], basalt("test", "std/io")),
    "test-http": (["std/http", "std/io"], basalt("test", "std/http")),
    "test-diag": (["std/diag", "selfhost/llvm"], basalt("test", "std/diag")),
    # 标准库剩下的几个小包：r559 改了 JSON 的报错，jsonrpc 的测试在 CI 上红了三版才看到
    "test-std": (STD, basalt("test", *STD_REST)),
    "test-llvm": (BACK, basalt("test", "selfhost/llvm")),
    # basalt fix 靠检查器给的改法：前端、标准库动了它也会跟着变（r505 改了一条报错，这里红了四版才发现）
    "test-driver": (FRONT + STD + ["selfhost/driver", "selfhost/link", "selfhost/pkg", "selfhost/llvm"], basalt("test", "selfhost/driver")),
    "test-syntax": (["selfhost/syntax"], basalt("test", "selfhost/syntax")),
    "hot": (["selfhost/driver", "selfhost/link", "selfhost/llvm", "std/diag/runtime", "tools/check/hot.py"], python("tools/check/hot.py", FAST.as_posix())),
    "crash-box": (["std/diag/runtime", "selfhost/link/dress.bsl", "tools/check/crash_box.py"], python("tools/check/crash_box.py", FAST.as_posix())),
    "words": (["selfhost/syntax", "selfhost/front/sema/phrasebook.bsl", "selfhost/front/sema/foreign", "tools/check/words.py"],
              python("tools/check/words.py", FAST.as_posix())),
    "attrs": (["selfhost/front/sema/attributes.bsl", "selfhost/front/sema/checker.bsl", "selfhost/front/sema/resolve.bsl", "tools/check/attrs.py"],
              python("tools/check/attrs.py", FAST.as_posix())),
    "crypto": (["std/crypto", "tools/check/crypto.py"], lambda: run(["uv", "run", "--no-project", "--with", "cryptography", "python", "-X", "utf8",
                                                                     "tools/check/crypto.py", "--cases", "600", "--basalt", FAST.as_posix()])),
    # 只在别的系统上才编到的代码，本机平时查不出
    "check-linux": ([], basalt("check", "--deny-warnings", "--target=x86_64-linux")),
    "linux": (STD + ["selfhost/link"], linux),
    "check-macos": ([], basalt("check", "--deny-warnings", "--target=aarch64-macos")),
    "check-32bit": (STD + ["selfhost"], basalt("check", "--deny-warnings", "--target=i686-linux")),
    # 编译器自己在 32 位上跑得起来：只查看不出来（r767：记大小的那格没对齐，i686 上一编就停，CI 上才红）
    "front-32bit": (FRONT, basalt("test", "selfhost/front/sema/types.bsl", "selfhost/syntax", "--target=i686-linux", "--runner=python tools/dev/in_wsl.py")),
}


def changed():
    """和 master 比改了哪些文件（没提交的、新加的都算）"""
    files = git("diff", "--name-only", "origin/master").splitlines()
    files += git("ls-files", "--others", "--exclude-standard").splitlines()
    return files


def pick(files):
    return [n for n, (starts, _) in GROUPS.items() if not starts or any(f.startswith(tuple(starts)) for f in files)]


# 上一次预检没过、这次改的只是这些：过了的组不重跑，只跑看得见它的那几组。别的（编译器、标准库）动了就全部重来
SEEN_BY = {
    "tests/codegen/": ["codegen"],
    "tests/debug/": ["debug", "debug-linux"],
    "tests/translate/": ["translate"],
    "tests/cases/": ["cases-run", "cases-sema", "cases-sema-mac", "cases-wasi", "cases-32bit"],
    "docs/syntax.md": ["test-ide"],
    "docs/": [],
    "tools/check/hot.py": ["hot"],
    "tools/check/crypto.py": ["crypto"],
    "tools/check/attrs.py": ["attrs"],
    "tools/check/words.py": ["words"],
    "tools/check/crash_box.py": ["crash-box"],
    "tools/check/lsp_open.py": ["open"],
    "tools/check/release_cases.py": ["cases-release"],
    "tools/check/": [],
}
PASSED = OUT / "passed.json"


def state():
    """现在这棵树：从哪个提交起、改过的文件各是什么内容"""
    files = {}
    for f in changed():
        at = ROOT / f
        files[f] = hashlib.sha1(at.read_bytes()).hexdigest() if at.exists() else ""
    return {"base": git("rev-parse", "origin/master"), "files": files}


def remembered(now):
    """上一次没过的那趟里已经过了、这次改的又碰不着的组"""
    try:
        old = json.loads(PASSED.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return set()
    if old["base"] != now["base"]:
        return set()
    touched = {f for f in old["files"].keys() | now["files"].keys() if old["files"].get(f) != now["files"].get(f)}
    again = set()
    for f in touched:
        seen = next((groups for start, groups in SEEN_BY.items() if f.startswith(start)), None)
        if seen is None:
            return set()
        again.update(seen)
    return set(old["passed"]) - again


def step(name, work):
    t = time.time()
    code, out = work()
    if stopped.is_set():
        return name, 0  # 别的先定了不过：这一步没跑完，不算它的
    (OUT / f"{name}.txt").write_text(out, encoding="utf-8")
    lines = [x for x in out.splitlines() if x.strip() and not x.startswith(("ok ", "slow "))]
    sums = re.findall(r"^(\d+) passed, (\d+) failed", out, re.M)
    if len(sums) > 1:  # 一组里跑了几个包：加起来，不只说最后一个的
        lines.append(f"{sum(int(a) for a, _ in sums)} passed, {sum(int(b) for _, b in sums)} failed in {len(sums)} packages")
    if code == 0 and name in GROUPS:
        passed_now.add(name)
    say(f"{'ok  ' if code == 0 else 'FAIL'} {name:<17} {time.time() - t:4.0f} s  {lines[-1][:120] if lines else ''}")
    return name, code


def together(works):
    """同时跑几步，返回没过的"""
    with ThreadPoolExecutor(AT_ONCE) as pool:
        done = {n: pool.submit(step, n, w) for n, w in works.items()}
        return [n for n, d in done.items() if isinstance(d.exception(), Failed) or d.result()[1]]


def twice(name):
    """跑一组；没过就当场再跑一次没过的那几条，还不过就把别的都停掉"""
    work = GROUPS[name][1]
    code, out = work()
    if code == 0 or stopped.is_set():
        return code, out
    (OUT / f"{name}.first.txt").write_text(out, encoding="utf-8")
    say(f"again {name}")
    code, out = failed_only(work, out)()
    if code == 0:
        say(f"FLAKY {name} (the first output is in basalt-out/release/{name}.first.txt)")
    elif not stopped.is_set():
        (OUT / f"{name}.txt").write_text(out, encoding="utf-8")
        stop_all()
        raise Failed(name)
    return code, out


class Failed(Exception):
    pass


def show(name):
    lines = (OUT / f"{name}.txt").read_text(encoding="utf-8").splitlines()
    bad = [i for i, x in enumerate(lines) if x.startswith("FAIL") or "error[" in x or "warning[" in x or "Traceback" in x]
    first = bad[0] if bad else max(0, len(lines) - 25)
    print(f"---- {name}\n" + "\n".join(x[:240] for x in lines[first:first + 25]), flush=True)


def overwritten(files, said):
    """已有的用例、测试文件被整个换掉了（写新用例时撞了名字，2026-12-26、28 两次）：原来的行剩下不到一半的列出来。
    真要重写的，在提交说明里提一句文件名"""
    bad = []
    for f in files:
        at = ROOT / f
        if not (f.startswith("tests/cases/") or f.endswith("_test.bsl")) or not at.is_file():
            continue
        code, text = run(["git", "show", f"origin/master:{f}"])
        old = [x.strip() for x in text.splitlines() if x.strip()] if code == 0 else []  # 新文件没有旧的
        new = set(x.strip() for x in at.read_text(encoding="utf-8").splitlines())
        if len(old) > 5 and sum(x in new for x in old) * 2 < len(old) and at.name not in said:
            bad.append(f)
    return bad


def precheck(said=""):
    lost = overwritten(changed(), said)
    if lost:
        sys.exit(f"PRECHECK FAILED: most of what was in {', '.join(lost)} is gone: "
                 "a new test written over an old one? (name the file in the commit message if it's meant)")
    code, out = run(["powershell", "-NoProfile", "-File", "tools/dev/fast.ps1", "-Name", "b3"])
    if code or not FAST.exists():
        sys.exit(f"PRECHECK FAILED: the fast compiler doesn't build\n{out[-3000:]}")
    run([FAST, "fmt", "selfhost", "std"])  # 忘了格式化不算没过：排好了接着走
    python("tools/gen/lang_docs.py")()  # 改了 syntax.md 忘了重生成悬停的说明，也一样
    bad = together(CHEAP)
    if bad:
        for n in bad:
            show(n)
        sys.exit(f"PRECHECK FAILED: {', '.join(bad)}")
    now = state()
    kept = remembered(now)
    passed_now.update(kept)
    groups = [n for n in pick(changed()) if n not in kept]
    if kept:
        say(f"passed before, nothing they see has changed: {' '.join(sorted(kept))}")
    say(f"groups: {' '.join(groups)}")
    still = together({n: lambda n=n: twice(n) for n in groups})
    if still:
        PASSED.write_text(json.dumps({**now, "passed": sorted(passed_now - set(still))}), encoding="utf-8")
        for n in still:
            show(n)
        sys.exit(f"PRECHECK FAILED: {', '.join(still)}")
    PASSED.unlink(missing_ok=True)


# ---------------------------------------------------------------- 编、推送、装

def swap(src, dst):
    """换掉正跑着的 exe：能改名、不能覆盖。旧的改名留着，上一份旧的还被占着就换个名字"""
    old = dst.with_name(f"{dst.stem}.old.exe")
    for name in (old, dst.with_name(f"{dst.stem}.old-{int(time.time())}.exe")):
        try:
            if dst.exists():
                os.replace(dst, name)
            break
        except OSError:
            continue
    for left in range(20, -1, -1):  # 刚编好的 exe 杀毒软件可能正在扫：等一会儿再拷
        try:
            return shutil.copy2(src, dst)
        except PermissionError:
            if left == 0:
                raise
            time.sleep(1)


def release(version, message, committed=False):
    if not committed:
        say("commit")
        git("add", "-A")
        git("commit", "-q", "--allow-empty", "-F", message)  # 都分开提交过了的也留一条：说明在它上面，--resume 照它认
    git("fetch", "-q", "origin")
    git("merge", "-q", "--no-edit", "origin/master")  # 别处推的先合进来
    exe = BIN / f"basalt-{version}.exe"
    code, out = run([BIN / "basalt-core.exe", "build", "selfhost/main.bsl", "--release", "--checks", "-o", exe,
                     "--out-dir=build/win-debug/rc"], BASALT_FRESH="0")
    if code:
        sys.exit(f"NOT PUSHED: the release compiler doesn't build\n{out[-3000:]}")
    code, out = run([exe, "test-cases", "sema", "run/for", "run/error"])  # 优化过的那份也跑得对
    if code:
        sys.exit(f"NOT PUSHED: the release compiler fails\n{out[-3000:]}")
    branch = git("branch", "--show-current")
    git("merge", "-q", "--ff-only", branch, cwd=MAIN)
    git("push", "-q", "origin", "master", cwd=MAIN)
    head = git("rev-parse", "HEAD")
    if git("ls-remote", "origin", "refs/heads/master")[:40] != head:
        sys.exit("NOT PUSHED: remote differs")
    say(f"PUSHED {head[:8]}")

    e = {k: v for k, v in os.environ.items() if k not in ("BASALT_HOME", "BASALT_DAEMON")}
    p = subprocess.run(["powershell", "-NoProfile", "-File", str(MAIN / "build.ps1")], cwd=MAIN, env=e,
                       stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if p.returncode:
        sys.exit(f"NOT INSTALLED\n{p.stdout.decode('utf-8', 'replace')[-3000:]}")
    built = MAIN / "build" / "win-debug"
    for name in ("basalt-core.exe", "basalt.exe", "basalt-stage1.exe"):  # 编辑器在这个工作树里起的是这里的；fast.ps1 用第一级
        try:
            swap(built / name, BIN / name)
        except PermissionError:  # 主检出已经装好；这里的正用着（fast.ps1 正拿第一级编东西）：不算没装成
            say(f"{name} is in use in this worktree, not replaced here: copy it from {built} later")
    say("installed")


def open_neighbors():
    """语言服务把旁边的仓库都打开一遍：给泛型造占位实例的路，命令行的 check 走不到；再跑一遍界面库的测试"""
    def one(name):
        place = ROOT.parent / name
        dirty = bool(git("status", "--porcelain", cwd=place))  # 正改到一半的：诊断不算，崩了才算
        code, out = run([sys.executable, "-X", "utf8", "tools/check/lsp_open.py", place.as_posix(), "--exe",
                         (MAIN / "build/win-debug/basalt.exe").as_posix()], home=MAIN)
        if not dirty and not out.rstrip().endswith(" 0 diagnostics"):
            code = code or 1  # 没改过的仓库里冒出来的诊断：不是误报就是弄坏了它
        return code, f"{'(uncommitted changes there) ' if dirty else ''}{out}"
    jobs = {f"open-{n}": lambda n=n: one(n) for n in NEIGHBORS if (ROOT.parent / n).is_dir()}
    ui = ROOT.parent / "basalt-ui"
    if ui.is_dir():  # 标准库改了行为（JSON 怎么排），编得过、测试才看得出来：四百来条，半分钟
        jobs["test-basalt-ui"] = lambda: run(
            [MAIN / "build/win-debug/basalt.exe", "test", "dom", "kit", "view"], home=MAIN, cwd=ui)
    together(jobs)


def ci():
    code, out = run(["gh", "run", "list", "--workflow", "ci.yml", "--branch", "master", "--limit", "40",
                     "--json", "conclusion,status,headSha,url,databaseId"])
    if code:
        return say("CI on master: can't ask GitHub")
    done = [r for r in json.loads(out) if r["status"] == "completed" and r["conclusion"] != "cancelled"]
    if not done:  # 推得勤的时候前面的都被取消了；也说一声：排着的下一版看到这行才起
        return say("CI on master: none of the last 40 runs finished")
    last, which = done[0], ""
    # 每次都看各项：macOS、交叉的几个标着 continue-on-error，它们红了整个流程照样是 success
    # （macOS 上发送堵死事件循环，红了一整天没人看见，2026-12-29）；cancelled 常常只是没排到机器
    code, out = run(["gh", "run", "view", last["databaseId"], "--json", "jobs"])
    if not code:
        bad = [f"{j['name']} {j['conclusion']}" for j in json.loads(out)["jobs"]
               if j["conclusion"] not in ("success", "skipped")]
        which = f" ({', '.join(bad)})" if bad else ""
    say(f"CI on master, the last finished one: {last['conclusion']}{which} {last['headSha'][:8]} {last['url']}")


def step_aside():
    """低一档的优先级（子进程跟着继承）：几十个测试把核占满时，出片、IDE、人手头的活照样跑得动"""
    if os.name == "nt":
        import ctypes
        k = ctypes.windll.kernel32
        k.GetCurrentProcess.restype = ctypes.c_void_p
        k.SetPriorityClass(ctypes.c_void_p(k.GetCurrentProcess()), subprocess.BELOW_NORMAL_PRIORITY_CLASS)


def no_strays():
    if left := strays():
        sys.exit(f"new folders at the top of the repository: {' '.join(left)}; delete them, or 'git add' them yourself if they belong here")


def strays():
    """没进版本库、又在一个版本库里没有的顶层文件夹里的：多半是单跑什么东西时留下的缓存，git add -A 会把它们带进去
    （2026-12-29：r605 就这样提交过 654 个编译缓存）"""
    known = {x.split("/")[0] for x in git("ls-files", "-z").split("\0") if "/" in x}
    fresh = git("ls-files", "-z", "--others", "--exclude-standard").split("\0")
    return sorted({x.split("/")[0] + "/" for x in fresh if "/" in x and x.split("/")[0] not in known})


def main():
    step_aside()
    a = argparse.ArgumentParser()
    a.add_argument("version", nargs="?")
    a.add_argument("message", nargs="?")
    a.add_argument("--dry", action="store_true")
    a.add_argument("--resume", action="store_true")
    a.add_argument("--groups", action="store_true")
    a = a.parse_args()
    if a.groups:
        return print("\n".join(pick(changed())))
    if not a.dry and (not a.version or not a.message or not Path(a.message).is_file()):
        sys.exit("give the version and a file with the commit message")
    OUT.mkdir(parents=True, exist_ok=True)
    git("fetch", "-q", "origin")
    said = Path(a.message).read_text(encoding="utf-8") if a.message else ""
    if a.resume:  # 只认刚才预检过的那个提交：最新的提交就是这份说明，编译器和标准库之后没再动过
        files = [x.split(maxsplit=1)[1] for x in git("status", "--porcelain").splitlines()]
        dirty = [x for x in files if not x.startswith("tools/dev/")]
        if git("log", "-1", "--format=%s") != said.splitlines()[0] or dirty:
            sys.exit(f"can't resume: the last commit isn't {a.message}, or files changed since: {', '.join(dirty[:5])}")
    else:
        no_strays()
        precheck(said)
        say("precheck passed")
        no_strays()  # 预检跑出来的也算（2027-01-02：WASI 上的用例删不掉自己的临时文件夹，r789～r791 各带进去一个）
    if a.dry:
        return
    release(a.version, a.message, a.resume)
    land_next()
    open_neighbors()
    ci()


if __name__ == "__main__":
    main()
