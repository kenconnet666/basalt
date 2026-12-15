#!/usr/bin/env python3
"""basalt 程序的 natvis（Visual Studio / WinDbg 的调试器格式化文件）生成器。
2026-12-15 用真的 WinDbg 引擎（NuGet 的 Microsoft.Debugging.Platform.DbgEng 做宿主，打开自写 minidump，.nvload + dx）验证过，结论：
  - natvis 的类型名只认能当 C++ 类型名读的写法，而且通配（*）对 basalt 的名字不起作用（std.core.collections.list.List(*) 登记不报错、但匹配不上），
    只有**一模一样的名字**（std.core.collections.list.List(u32)）能匹配上；
  - 切片 []T、可选 ?T、错误联合 E!T 的名字以 [ ? 开头或带 !，登记就失败（Failed to register NatVis for type）——natvis 表达不了。
    WinDbg 的 dx 直接显示它们的字段（ptr / len、value / has、err 带着 error.名字），已经能读；想让这几种也能用 natvis，
    要让 Windows 的 CodeView 类型名改成 C++ 风格（slice<u32> 之类），那会动 LLDB 的识别规则，没做。
所以 natvis 做成“按程序生成”：从程序的 PDB 里读出具体实例化出来的容器类型的名字（runtime/basalt_lldb.py 的 CONTAINERS 里认的那几种），
一个类型一条，配上显示和展开。
  python tools/gen_natvis.py 程序.pdb [-o 程序.natvis]     （要 llvm-pdbutil：工具链的 bin 里有；VS / WinDbg 里 .nvload 它）
  python tools/gen_natvis.py --check 程序.pdb 程序.natvis   （生成的文件是不是最新的）
用宿主程序验证的做法：NuGet 的 Microsoft.Debugging.Platform.DbgEng（dbgeng.dll 等，约 22 MB）+ 一个很小的 C++ 宿主（DebugCreate、OpenDumpFile、WaitForEvent、Execute），
打开 std.diag.minidump 写的转储，.nvload 之后 dx 看变量。注意：转储只带栈，堆上的元素（List 的 items）不在里面，展开不出来。
"""
import ast
import os
import re
import shutil
import subprocess
import sys
import xml.dom.minidom
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LLDB_PY = ROOT / "runtime" / "basalt_lldb.py"


def table(name):
    for node in ast.parse(LLDB_PY.read_text(encoding="utf-8")).body:
        if isinstance(node, ast.Assign) and node.targets[0].id == name:
            return ast.literal_eval(node.value)
    sys.exit(f"{name} not found in {LLDB_PY}")


def container_patterns():
    """CONTAINERS 里的名字正则（"^std[.]core[.]collections[.]list[.]List[(]" 之类）→ 编译过的正则 + 摘要名"""
    out = []
    for regex, summary, _provider in table("CONTAINERS"):
        r = regex.replace("[.]", "\\.").replace("[(]", "\\(")
        out.append((re.compile(r + r"[^`]*\)$"), summary))
    return out


def pdb_type_names(pdb):
    """程序的 PDB 里具体的结构体类型名（llvm-pdbutil dump -types）"""
    tool = shutil.which("llvm-pdbutil") or os.path.join(os.environ.get("LOCALAPPDATA", ""), "basalt", "toolchain", "llvm-mingw-20261202-ucrt-x86_64", "bin", "llvm-pdbutil.exe")
    text = subprocess.run([tool, "dump", "-types", pdb], capture_output=True, text=True, encoding="utf-8", errors="replace").stdout
    return sorted(set(re.findall(r"LF_STRUCTURE \[[^\]]*\] `([^`]+)`", text)))


# 每种类型怎么显示、展开（natvis 的内容）。键是 KINDS 里的摘要函数名 / CONTAINERS 里的摘要函数名
BODIES = {
    "slice_summary": """\
    <DisplayString>len={len}</DisplayString>
    <Expand>
      <Item Name="[len]">len</Item>
      <ArrayItems><Size>len</Size><ValuePointer>ptr</ValuePointer></ArrayItems>
    </Expand>""",
    "optional_summary": """\
    <!-- ?T 是 { value, has }；?*T 是 { ptr }：按有没有 has 这个成员分开（对没有的成员求值出错，那条 DisplayString 就跳过） -->
    <DisplayString Condition="has == 0">null</DisplayString>
    <DisplayString Condition="has != 0">{value}</DisplayString>
    <DisplayString Condition="ptr == 0">null</DisplayString>
    <DisplayString>{*ptr}</DisplayString>
    <Expand>
      <Item Name="value" Condition="has != 0">value</Item>
      <Item Name="*ptr" Condition="ptr != 0">*ptr</Item>
    </Expand>""",
    "error_union_summary": """\
    <DisplayString Condition="err != 0">error #{err}</DisplayString>
    <DisplayString>{value}</DisplayString>
    <Expand>
      <Item Name="value" Condition="err == 0">value</Item>
      <Item Name="err" Condition="err != 0">err</Item>
    </Expand>""",
    "list_summary": """\
    <DisplayString>len={items.len}</DisplayString>
    <Expand>
      <Item Name="[len]">items.len</Item>
      <ArrayItems><Size>items.len</Size><ValuePointer>items.ptr</ValuePointer></ArrayItems>
    </Expand>""",
    "deque_summary": """\
    <DisplayString>len={count}</DisplayString>
    <Expand>
      <Item Name="[len]">count</Item>
      <IndexListItems>
        <Size>count</Size>
        <ValueNode>buf.ptr[(head + $i) % buf.len]</ValueNode>
      </IndexListItems>
    </Expand>""",
    "atomic_summary": """\
    <DisplayString>{raw}</DisplayString>""",
    "map_summary": """\
    <!-- HashMap / Set：槽位按控制字节（最高位是 0 的才有条目）排，natvis 里不好表达，只给个数；LLDB 里能展开 -->
    <DisplayString>hash map</DisplayString>""",
}

# 名字固定的（LLDB 的 type summary add … bf16 / d64 …）
FIXED = [
    ("bf16", '<DisplayString>bf16 bits=0x{bits,x}</DisplayString>'),
    ("d64", '<DisplayString>d64 {w0}</DisplayString>'),
    ("d128", '<DisplayString>d128 {w0} {w1}</DisplayString>'),
    ("d256", '<DisplayString>d256 {w0} {w1} {w2} {w3}</DisplayString>'),
    ("d512", '<DisplayString>d512 {w0} {w1} {w2} {w3} {w4} {w5} {w6} {w7}</DisplayString>'),
    ("#Fixed(*)", '<DisplayString>{raw} (fixed point raw)</DisplayString>'),
]


def render(pdb):
    pats = container_patterns()
    out = [
        '<?xml version="1.0" encoding="utf-8"?>',
        "<!-- 生成的：python tools/gen_natvis.py（不要手改）；类型名来自这个程序的 PDB，规则来自 runtime/basalt_lldb.py 的 CONTAINERS -->",
        '<AutoVisualizer xmlns="http://schemas.microsoft.com/vstudio/debugger/natvis/2010">',
    ]
    for name in pdb_type_names(pdb):
        for rx, summary in pats:
            if rx.match(name):
                out.append(f'  <Type Name="{name}">')
                out.append(BODIES[summary])
                out.append("  </Type>")
                break
    out.append("</AutoVisualizer>")
    return escape_names("\n".join(out) + "\n")


def escape_names(text):
    # Name="…" 里的 < > & 要转义（切片 / 可选 / 错误联合的名字里有 ? [ ] ! 都不用转义；只有通配里偶然的符号）
    return re.sub(r'Name="([^"]*)"', lambda m: 'Name="%s"' % m.group(1).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"), text)


def main():
    args = [x for x in sys.argv[1:] if not x.startswith("--")]
    if "--check" in sys.argv:
        pdb, natvis = args
        text = render(pdb)
        xml.dom.minidom.parseString(text.encode("utf-8"))
        if Path(natvis).read_text(encoding="utf-8") != text:
            sys.exit(f"{natvis} is out of date")
        print("natvis: up to date")
        return
    pdb = args[0]
    text = render(pdb)
    xml.dom.minidom.parseString(text.encode("utf-8"))  # 合法的 XML
    out = args[args.index("-o") + 1] if "-o" in args else str(Path(pdb).with_suffix(".natvis"))
    Path(out).write_text(text, encoding="utf-8", newline="\n")
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
