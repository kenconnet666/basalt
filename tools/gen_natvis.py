#!/usr/bin/env python3
"""runtime/basalt.natvis 的生成器（Visual Studio / WinDbg 的调试器格式化文件）。
用户 2026-12-15 定的“格式化规则统一”：认哪些类型的名字只在 runtime/basalt_lldb.py 的 KINDS / CONTAINERS 里写一份（正则），
这里按它们读出来（ast，不加载 lldb），换成 natvis 的通配写法，再配上每种类型怎么显示、怎么展开；LLDB 和 natvis 认的类型因此总是同一批。
  python tools/gen_natvis.py          写 runtime/basalt.natvis
  python tools/gen_natvis.py --check  文件是不是最新的、是不是合法的 XML（tests/debug/debug.py 开头跑它）
没验证过 Visual Studio / WinDbg 里的样子（这台机器上没有）；XML 的合法性、类型名和 LLDB 一致由 --check 查。
"""
import ast
import re
import sys
import xml.dom.minidom
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LLDB_PY = ROOT / "runtime" / "basalt_lldb.py"
OUT = ROOT / "runtime" / "basalt.natvis"


def table(name):
    for node in ast.parse(LLDB_PY.read_text(encoding="utf-8")).body:
        if isinstance(node, ast.Assign) and node.targets[0].id == name:
            return ast.literal_eval(node.value)
    sys.exit(f"{name} not found in {LLDB_PY}")


def wildcard(regex):
    """LLDB 的名字正则（不写反斜杠的那种）→ natvis 的通配名字（可能不止一个）"""
    r = regex.lstrip("^")
    names = [""]
    i = 0
    while i < len(r):
        if r.startswith("[.]", i):
            piece, i = ".", i + 3
        elif r.startswith("[(]", i):
            piece, i = "(", i + 3
        elif r.startswith("[[]", i):
            piece, i = "[", i + 3
        elif r.startswith("[]]", i):
            piece, i = "]", i + 3
        elif r.startswith("[?]", i):
            piece, i = "?", i + 3
        elif r.startswith("(:0)?", i):  # 可有可无：两种写法
            names = [n + s for n in names for s in ("", ":0")]
            i += 5
            continue
        elif r.startswith("(", i):  # (A|B)
            j = r.index(")", i)
            alts = r[i + 1 : j].split("|")
            names = [n + a for n in names for a in alts]
            i = j + 1
            continue
        else:
            piece, i = r[i], i + 1
        names = [n + piece for n in names]
    # 没有锚的（"!"）前后都通配；有 "(" 的容器名后面接实参
    if not regex.startswith("^"):
        return ["*" + n + "*" for n in names]
    return [n + ("*)" if n.endswith("(") else "*") for n in names]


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


def render():
    out = [
        '<?xml version="1.0" encoding="utf-8"?>',
        "<!-- 生成的：python tools/gen_natvis.py（不要手改）；类型名来自 runtime/basalt_lldb.py 的 KINDS / CONTAINERS -->",
        '<AutoVisualizer xmlns="http://schemas.microsoft.com/vstudio/debugger/natvis/2010">',
    ]

    def add(names, body):
        for n in names:
            out.append(f'  <Type Name="{n}">')
            out.append(body)
            out.append("  </Type>")

    # 字符串：[]u8 比一般的切片更具体，放前面
    add(["[]u8", "[:0]u8"], '    <DisplayString>{ptr,[len]s8}</DisplayString>\n    <StringView>ptr,[len]s8</StringView>')
    for _recognizer, summary, _provider, regex in table("KINDS"):
        if regex is None or summary not in BODIES:
            out.append(f"  <!-- {summary}：按名字认不出来（用户起的名字），natvis 不写 -->")
            continue
        add(wildcard(regex), BODIES[summary])
    for regex, summary, _provider in table("CONTAINERS"):
        add(wildcard(regex), BODIES[summary])
    for name, body in FIXED:
        add([name], "    " + body)
    out.append("</AutoVisualizer>")
    text = "\n".join(out) + "\n"
    return escape_names(text)


def escape_names(text):
    # Name="…" 里的 < > & 要转义（切片 / 可选 / 错误联合的名字里有 ? [ ] ! 都不用转义；只有通配里偶然的符号）
    return re.sub(r'Name="([^"]*)"', lambda m: 'Name="%s"' % m.group(1).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"), text)


def main():
    text = render()
    xml.dom.minidom.parseString(text.encode("utf-8"))  # 合法的 XML
    if "--check" in sys.argv:
        if not OUT.exists() or OUT.read_text(encoding="utf-8") != text:
            sys.exit(f"{OUT} is out of date: run python tools/gen_natvis.py")
        print("natvis: up to date")
        return
    OUT.write_text(text, encoding="utf-8", newline="\n")
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
