#!/usr/bin/env python3
"""读工具链里 LLVM SDK 的 llvm-c 头文件，生成 selfhost/llvm/llvm.bsl：LLVM 的 C 接口的 basalt 绑定。

做法（自己定的，自举 ④）：运行时按名字从 libLLVM（Windows 的 libLLVM-23.dll、Linux 的 libLLVM.so.23，和 basalt.dll 放在一起）
取函数（同 emit.bsl 载 basalt.dll 的 Ext）；不改包的格式（package.jsonc 的 C 配置没有指到工具链里头文件的写法），
LLVM 升级时重跑这个脚本。同时写 native/llvm_c_symbols.txt（用到的函数名，Linux 上 libbasalt.so 照它链进来、露出去）。

  python tools/gen/llvm_c.py [SDK 的 include 目录]

映射：LLVMXxxRef → *Xxx（空结构体，只当指针用；参数是 ?*Xxx，C 那边可能给 / 收空指针），LLVMBool → i32，
const char * → ?[*:0]const u8，别的指针按 C 的规矩可空；C 的枚举值都不重复、不是位标志的翻成 enum(i32)，
别的（DIFlags 这类位标志）翻成整数和常量。名字去掉 LLVM 前缀、改成 snake_case。废弃的（LLVM_ATTRIBUTE_C_DEPRECATED）不要。
"""
import os
import re
import sys

import bsl_fmt

HEADERS = ["Types.h", "Core.h", "Comdat.h", "DebugInfo.h", "Target.h", "TargetMachine.h", "Analysis.h", "BitWriter.h", "BitReader.h", "Linker.h",
           "Error.h", "Support.h", "Transforms/PassBuilder.h", "Orc.h", "LLJIT.h"]  # Orc / LLJIT：测试里直接跑生成的函数
KEYWORDS = set("and as break catch comptime const continue distinct else enum error export extern "
               "false fn for if import interface null opaque or orelse pub return struct switch threadlocal true "
               "undefined union unreachable var while type test".split())

OPTIONAL_TARGETS = ("RISCV", "LoongArch", "PowerPC", "SystemZ", "Mips", "ARM", "SPIRV", "WebAssembly", "AMDGPU")
NO_ASM_TARGETS = ("SPIRV",)  # 没有汇编解析器、反汇编器（SPIR-V 是二进制的中间格式）


def snake(name):
    name = name.replace("AArch64", "Aarch64").replace("RISCV", "Riscv")  # 架构名是一个词：aarch64、riscv
    s = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", name)
    s = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", s)
    s = s.lower()
    if s in KEYWORDS or not re.match(r"[a-z_]", s):
        s = s + "_"
    return s

def common_prefix(xs):
    p = xs[0]
    for x in xs[1:]:
        while not x.startswith(p):
            p = p[:-1]
    return p

def pascal(name):  # basalt 的类型名：DIBuilder → DiBuilder、AtomicRMWBinOp → AtomicRmwBinOp
    return "".join(w[:1].upper() + w[1:] for w in snake(name).strip("_").split("_") if w)

def strip_comments(t):
    t = re.sub(r"/\*.*?\*/", " ", t, flags=re.S)
    t = re.sub(r"//[^\n]*", " ", t)
    return t

def main():
    inc = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.environ.get("LOCALAPPDATA", ""), "basalt", "toolchain",
                                                             "basalt-llvm-23.1.7-3", "include")
    root = os.path.join(inc, "llvm-c")
    texts = []
    for h in HEADERS:
        with open(os.path.join(root, h), encoding="utf-8") as f:
            texts.append(strip_comments(f.read()))
    text = "\n".join(texts)
    # 废弃的声明整个去掉
    text = re.sub(r"LLVM_ATTRIBUTE_C_DEPRECATED\((?:[^()]|\([^()]*\))*\)\s*;", ";", text)
    text = re.sub(r"^\s*#.*$", "", text, flags=re.M)  # 预处理指令

    opaque = {}  # LLVMModuleRef → Module
    for m in re.finditer(r"typedef\s+struct\s+(\w+)\s*\*\s*(LLVM\w+Ref)\s*;", text):
        opaque[m.group(2)] = pascal(m.group(2)[4:-3])
    ints = {"LLVMBool": "i32", "LLVMAttributeIndex": "u32", "LLVMDWARFTypeEncoding": "u32", "LLVMMetadataKind": "u32"}
    for m in re.finditer(r"typedef\s+(unsigned|int|uint64_t|uint8_t|unsigned\s+int)\s+(LLVM\w+)\s*;", text):
        ints.setdefault(m.group(2), {"unsigned": "u32", "int": "i32", "uint64_t": "u64", "uint8_t": "u8"}.get(m.group(1), "u32"))
    fnptrs = set(m.group(1) for m in re.finditer(r"typedef\s+[^;()]*\(\s*\*\s*(LLVM\w+)\s*\)\s*\([^;]*\)\s*;", text))

    # 枚举：typedef enum { … } Name;  和  enum Name { … }; typedef … （LLVM 两种都有）
    enums = []
    for m in re.finditer(r"typedef\s+enum\s*\w*\s*\{([^}]*)\}\s*(LLVM\w+)\s*;", text):
        enums.append((m.group(2), m.group(1)))
    for m in re.finditer(r"\benum\s+(LLVM\w+)\s*\{([^}]*)\}\s*;", text):
        enums.append((m.group(1), m.group(2)))
    for m in re.finditer(r"typedef\s+enum\s+(LLVM\w+)\s+(LLVM\w+)\s*;", text):
        for n, body in list(enums):
            if n == m.group(1):
                enums.append((m.group(2), body))
    enum_out = []
    enum_types = {}
    consts = {}
    seen_enum = set()
    for name, body in enums:
        if name in seen_enum:
            continue
        seen_enum.add(name)
        items = []
        cur = -1
        for part in [p.strip() for p in body.split(",") if p.strip()]:
            if "=" in part:
                k, v = [x.strip() for x in part.split("=", 1)]
                expr = v
                for ck, cv in sorted(consts.items(), key=lambda kv: -len(kv[0])):
                    expr = re.sub(r"\b%s\b" % re.escape(ck), str(cv), expr)
                expr = re.sub(r"(\d+)[uUlL]+\b", r"\1", expr)
                try:
                    cur = int(eval(expr, {"__builtins__": {}}))
                except Exception:
                    cur = None
            else:
                k = part
                cur = None if cur is None else cur + 1
            if cur is None:
                break
            consts[k] = cur
            items.append((k, cur))
        if not items:
            continue
        flags = "<<" in body or "|" in body
        vals = [v for _, v in items]
        bname = pascal(name[4:])
        if flags or len(set(vals)) != len(vals) or any(v < -(1 << 31) or v >= (1 << 31) for v in vals):
            enum_types[name] = "u32" if all(v >= 0 for v in vals) and max(vals) >= (1 << 31) else "i32"
            for k, v in items:
                enum_out.append(("const", k, v, enum_types[name]))
            continue
        # 成员名：去掉 LLVM，再去掉都有的、到单词边界为止的前缀（IntEQ / IntNE → eq / ne；RealOEQ / RealPredicateTrue → oeq / predicate_true）
        rest = [k[4:] if k.startswith("LLVM") else k for k, _ in items]
        prefix = common_prefix(rest)
        while prefix and any(len(r) <= len(prefix) or not r[len(prefix)].isupper() for r in rest):
            prefix = prefix[:-1]
        # 再去掉都有的后缀（ExternalLinkage / PrivateLinkage → external / private；VoidTypeKind → void_），去完不能有空的
        rest = [r[len(prefix):] for r in rest]
        suffix = common_prefix([r[::-1] for r in rest])[::-1]
        while suffix and any(len(r) <= len(suffix) or not suffix[0].isupper() for r in rest):
            suffix = suffix[1:]
        if suffix:
            rest = [r[:-len(suffix)] for r in rest]
        members = []
        used = set()
        for (k, v), r in zip(items, rest):
            mname = snake(r)
            while mname in used:
                mname += "_"
            used.add(mname)
            members.append((mname, v))
        enum_types[name] = bname
        enum_out.append(("enum", bname, members))

    structs = {}  # LLVMJITSymbolFlags → JitSymbolFlags（ctype 用；下面解析结构体时一个个加进来）
    ptr_alias = {}  # LLVMOrcCSymbolMapPairs → LLVMOrcCSymbolMapPair

    def ctype(t, is_ret, out=False, nullable=False):
        t = re.sub(r"\s+", " ", t.strip())
        t = t.replace("const ", "const_").replace(" *", "*").replace("* ", "*")
        base = t.replace("const_", "")
        stars = base.count("*")
        core = base.replace("*", "").strip()
        const = t.startswith("const_")
        simple = {"void": "void", "int": "i32", "unsigned": "u32", "unsigned int": "u32", "uint64_t": "u64", "int64_t": "i64",
                  "uint32_t": "u32", "int32_t": "i32", "uint8_t": "u8", "uint16_t": "u16", "double": "f64", "size_t": "usize",
                  "long long": "i64", "unsigned long long": "u64", "char": "u8", "float": "f32", "bool": "bool"}
        if core in ptr_alias:  # typedef LLVMOrcCSymbolMapPair *LLVMOrcCSymbolMapPairs;
            core = ptr_alias[core]
            stars += 1
        if core in structs:
            name = structs[core]
            if stars == 0:
                return name
            if stars == 1:
                return ("?*" if out else "?[*]") + ("const " if const else "") + name
            return None
        if core in opaque:
            name = opaque[core]
            if stars == 0: # 返回的 LLVMErrorRef 没错时是空的
                return ("*" if is_ret and not nullable and name != "Error" else "?*") + name
            if stars == 1:
                return ("?*?*" if out else "?[*]?*") + name
            return None
        if core in ints:
            core = ints[core]
        elif core in enum_types:
            core = enum_types[core]
        elif core in fnptrs:
            return "?*anyopaque" if stars == 0 else None
        elif core in simple:
            core = simple[core]
        else:
            return None
        if stars == 0:
            return core
        if core == "u8" and stars == 1: # 返回的 char * 是 C 的字符串（LLVMPrintModuleToString，用 dispose_message 放）
            if const and not is_ret and not out: # 后面跟着长度：一段字节（LLVMConstStringInContext2、LLVMLookupIntrinsicID）
                return "?[*]const u8"
            return "?[*:0]const u8" if const else ("?[*:0]u8" if is_ret else "?[*]u8")
        if core == "u8" and stars == 2:
            return "?*const ?[*:0]const u8" if t.count("const_") == 2 else "?*?[*:0]u8"  # const char *const *argv：命令行
        if core == "void" and stars == 1:
            return "?*anyopaque"
        if stars == 1:
            return ("?*" if out else "?[*]") + ("const " if const else "") + core
        return None

    # C 的结构体（ORC 的符号表这些）：typedef struct { 字段; … } LLVMName;，字段的类型都认得才要（basalt 的结构体和 C 的布局一样）
    struct_out = []
    for m in re.finditer(r"typedef\s+struct\s*\w*\s*\{([^{}]*)\}\s*(LLVM\w+)\s*;", text):
        body, cname = m.group(1), m.group(2)
        fields = []
        ok = True
        for part in [x.strip() for x in body.split(";") if x.strip()]:
            fm = re.match(r"(.*?)(\w+)$", part)
            if not fm or not fm.group(1).strip():
                ok = False
                break
            ft = ctype(fm.group(1), False, out=True)
            if ft is None:
                ok = False
                break
            fields.append((snake(fm.group(2)), ft))
        if ok and fields:
            structs[cname] = pascal(cname[4:])
            struct_out.append((structs[cname], fields))
    for m in re.finditer(r"typedef\s+(LLVM\w+)\s*\*\s*(LLVM\w+)\s*;", text):
        if m.group(1) in structs:
            ptr_alias[m.group(2)] = m.group(1)

    fns = []
    seen = set()
    for m in re.finditer(r"LLVM_C_ABI\s+([^;{}()]+?)\b(LLVM\w+)\s*\(([^;{}]*?)\)\s*;", text):
        ret, name, params = m.group(1), m.group(2), m.group(3).strip()
        if name in seen:
            continue
        seen.add(name)
        # 找东西、走链表的（LLVMGetNamedFunction、LLVMGetNextInstruction、LLVMIsAInstruction、LLVMGetBasicBlockTerminator……）可能给空：
        # 返回可空的；别的（LLVMGetParam、LLVMGetPoison、LLVMBuildAdd……）不会给空
        maybe_null = re.match(r"LLVM(Orc\w*?)?(IsA|Lookup|GetFirst|GetLast|GetNext|GetPrevious|GetNamed|GetBasicBlockTerminator|GetInsertBlock"
                              r"|GetMetadata|GetInitializer|GetComdat|GetSubprogram|GetCurrentDebugLocation|GetPersonalityFn|GetEntryBasicBlock"
                              r"|GetBasicBlockParent|GetInstructionParent|GetNormalDest|GetUnwindDest|GetParentCatchSwitch|GetElementType"
                              r"|GetErrorTypeId|GetStringAttributeAtIndex|GetEnumAttributeAtIndex|GetCallSiteStringAttribute|GetCallSiteEnumAttribute|GetSourceFileName|GetTarget\b|GetTargetFromName|GetDefaultTargetTriple|GetHostCPU)", name) is not None
        rt = ctype(ret, True, nullable=maybe_null)
        if rt is None:
            continue
        ps = []
        ok = True
        if params and params != "void":
            raw = []  # (C 的类型, 是不是写成了 [])
            for p in params.split(","):
                p = p.strip()
                arr = p.endswith("]")
                p = re.sub(r"\[[^\]]*\]$", "", p).strip()
                pm = re.match(r"(.*?)(\b\w+)?$", p)
                ty = p
                if pm and pm.group(2) and pm.group(1).strip() and pm.group(2) not in ("int", "unsigned", "char", "double", "void") and not pm.group(2).startswith("LLVM"):
                    ty = pm.group(1)
                raw.append((ty, arr))
            counts = ("unsigned", "unsigned int", "size_t", "uint64_t", "uint32_t", "int", "int64_t")
            def is_ptr(t):
                return "*" in t
            for i, (ty, arr) in enumerate(raw):
                # 指针后面（隔着别的指针参数）跟一个整数（个数）的是数组（LLVMValueRef *Args, unsigned NumArgs；
                # LLVMAddIncoming 的 Values, Blocks, Count），别的是单个指针（输出参数、单个对象）
                j = i + 1
                while j < len(raw) and is_ptr(raw[j][0]) and is_ptr(ty):
                    j += 1
                nxt = raw[j][0].replace("const", "").strip() if j < len(raw) else ""
                out = not arr and nxt not in counts
                bt = ctype(ty + ("*" if arr else ""), False, out)
                if bt is None:
                    ok = False
                    break
                ps.append(bt)
        if not ok:
            continue
        fns.append((name, ps, rt))

    # Target.h 里用宏（LLVM_TARGET）生成的初始化函数：绑定里没有，selfhost/llvm/target.bsl 的 register 按名字取；
    # Linux 上 libbasalt.so 要把它们链进来、露出去，写进 llvm_c_symbols.txt
    registers = []
    for arch in ("X86", "AArch64") + OPTIONAL_TARGETS:
        for part in ("TargetInfo", "Target", "TargetMC", "AsmPrinter", "AsmParser", "Disassembler"):
            if arch in NO_ASM_TARGETS and part in ("AsmParser", "Disassembler"):
                continue
            registers.append("LLVMInitialize" + arch + part)
    # 反汇编（Disassembler.h）：只有 selfhost/llvm/disasm.bsl 用，也是按名字取
    registers += ["LLVMCreateDisasmCPU", "LLVMSetDisasmOptions", "LLVMDisasmInstruction"]

    out = []
    out.append("//*\nLLVM 的 C 接口（llvm-c）的绑定，tools/gen/llvm_c.py 照工具链里 LLVM SDK 的头文件生成的，别手改。\n"
               "运行时按名字从 libLLVM 取函数（Api.load），同 emit.bsl 载 basalt.dll 的 Ext。\n"
               "LLVM 的头文件和它的许可：Apache License v2.0 with LLVM Exceptions（https://llvm.org/LICENSE.txt）。\n*//\n")
    out.append("import std.sys;\n")
    out.append("// 按名字取函数时第一个缺的（载 LLVM 失败时报它：库的版本不对、没露出这个符号）")
    out.append("pub var missing_symbol: []const u8 = \"\";\n")
    out.append("pub fn need(lib: *const sys.Library, T: type, name: [:0]const u8) !T {")
    out.append("    const p = lib.symbol(T, name);")
    out.append("    if (p == null) {")
    out.append("        if (missing_symbol.len == 0) missing_symbol = name;")
    out.append("        return error.missing_symbol;")
    out.append("    }")
    out.append("    return p;")
    out.append("}\n")
    ver = re.search(r"llvm-(\d+)\.", os.path.abspath(inc))
    out.append("// 生成时 SDK 的 LLVM 大版本（Windows 的库名 libLLVM-<它>.dll）")
    out.append("pub const version_major = %s;\n" % (ver.group(1) if ver else "23"))
    out.append("// ---------------------------------------------------------------- 句柄（只当指针用）\n")
    for n in sorted(set(opaque.values())):
        out.append("pub const %s = struct {};" % n)
    out.append("\n// ---------------------------------------------------------------- 结构体（布局同 C）\n")
    for n, fields in struct_out:
        out.append("pub const %s = struct {" % n)
        for fn_, ft in fields:
            out.append("    %s: %s," % (fn_, ft))
        out.append("};\n")
    out.append("\n// ---------------------------------------------------------------- 枚举和常量\n")
    for e in enum_out:
        if e[0] == "enum":
            _, n, members = e
            out.append("pub const %s = enum(i32) {" % n)
            for mn, v in members:
                out.append("    %s = %d," % (mn, v))
            out.append("};\n")
        else:
            _, k, v, t = e
            out.append("pub const %s: %s = %d;" % (snake(k[4:]), t, v))
    out.append("\n// ---------------------------------------------------------------- 函数（%d 个）\n" % len(fns))
    out.append("pub const Api = struct {")
    for n, ps, rt in fns:
        out.append("    %s: *fn (%s) %s," % (snake(n[4:]), ", ".join(ps), rt))
    out.append("")
    out.append("    // 从载进来的 libLLVM 里按名字取；缺哪个报 missing_symbol（名字记在 missing_symbol）。字段全是函数指针，照 names 的先后填：")
    out.append("    // 逐个写 .x = try need(…) 要 130 KB 机器码（2026-12-26，basalt size 看出来的）")
    out.append("    pub fn load(lib: *const sys.Library) !Api {")
    out.append("        comptime { if (#size_of(Api) != names.len * #size_of(usize)) #compile_error(\"Api has a field that isn't in names\"); }")
    out.append("        var out: Api = undefined;")
    out.append("        const slots = (&out as [*]*anyopaque)[0..names.len];")
    out.append("        for *slot, name in slots, names { slot.* = try need(lib, *anyopaque, name); }")
    out.append("        return out;")
    out.append("    }")
    out.append("")
    out.append("    const names = [_][:0]const u8{")
    for n, _, _ in fns:
        out.append("        \"%s\"," % n)
    out.append("    };")
    out.append("};")
    dst = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "selfhost", "llvm", "llvm.bsl")
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    with open(dst, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    bsl_fmt.fmt(dst)
    # Linux 上 libbasalt.so 静态链 LLVM：绑定用到的这些要整个链进来、露出去（CMakeLists.txt 读它，每个加 --undefined；版本脚本露出 LLVM*）
    syms = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "native", "llvm_c_symbols.txt")
    with open(syms, "w", encoding="utf-8", newline="\n") as f:
        f.write("".join(n + "\n" for n in [n for n, _, _ in fns] + registers))
    print("%d handles, %d structs, %d enums / constants, %d functions -> %s" % (len(set(opaque.values())), len(struct_out), len(enum_out), len(fns), os.path.normpath(dst)))

if __name__ == "__main__":
    main()
