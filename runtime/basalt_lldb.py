# basalt 的 lldb 格式化器（basalt debug 自动装；VS Code 的 CodeLLDB / lldb-dap 在 initCommands 里、JetBrains 插件在调试开始时
# command script import 这个文件；新的 LLDB 按类型的样子认，老的 LLDB 按类型名认，见末尾）。按调试信息里的类型的样子认（编译器的 emit_ir 的 di_type 怎么记的）：
#   切片 []T / [:0]T：{ ptr, len }——[]u8 显示成字符串，别的按元素展开（最多 10000 个）
#   可选 ?T：{ value, has }——没有值显示 null，有值显示值；?*T 在调试信息里是叫 ?*T 的 { ptr }（指针类型按名字认不出来），
#     空的显示 null，不空的展开它指着的
#   错误联合 !T：{ value, err }——出错显示 error.名字（错误值在调试信息里是枚举，直接读枚举名；读不到时查程序里的
#     bs_debug_error_names，它没人引用、可能被链接器当成没用到的删掉），没出错显示值；!void 就是错误的编号
#   带标签的联合：{ tag, payload }——显示 .变体 = 值，只展开当前那一支
#   d64 … d512（十进制）：调试信息里是叫 d64 的 { w0, w1, … }（64 位一段），解开成系数、小数位数、符号（同 std/core/math/decimal.bsl）
#   #Fixed(i32, 16)（二进制定点）：{ raw }，值是 raw / 2^16（小数的位数在类型名里）
#   bf16：按 f32 的高 16 位解开——Windows 的 PDB 里没有 bfloat，记成叫 bf16 的 { bits }；Linux 的 DWARF 是指向 __bf16 的 typedef，
#     lldb 认得类型、却只会按十六进制打（0x4049），读值的两个字节
import lldb
import struct

CATEGORY = "basalt"
MAX_STRING = 4096
MAX_CHILDREN = 10000


def _fields(t):
    t = t.GetCanonicalType()
    return [t.GetFieldAtIndex(i).GetName() for i in range(t.GetNumberOfFields())]


def is_slice(t, _dict):
    return t.GetName().startswith("[") and _fields(t) == ["ptr", "len"]


def is_optional(t, _dict):
    return t.GetName().startswith("?")


def is_error_union(t, _dict):
    name = t.GetName()
    # !void 只有 err（以前是一个 u16 的基本类型，老的程序还是那样）
    return "!" in name and (_fields(t) in (["value", "err"], ["err"]) or t.GetCanonicalType().GetTypeClass() == lldb.eTypeClassBuiltin)


def is_union(t, _dict):
    f = _fields(t)
    return f in (["tag", "payload"], ["tag"]) and t.GetCanonicalType().GetFieldAtIndex(0).GetType().GetCanonicalType().GetTypeClass() == lldb.eTypeClassEnumeration


def _raw(v):
    return v.GetNonSyntheticValue()


def _escape(s):
    out = []
    for c in s:
        if c == '"' or c == "\\":
            out.append("\\" + c)
        elif c == "\n":
            out.append("\\n")
        elif c == "\t":
            out.append("\\t")
        elif ord(c) < 32:
            out.append("\\x%02x" % ord(c))
        else:
            out.append(c)
    return "".join(out)


def _is_byte(t):
    return t.GetCanonicalType().GetName() in ("u8", "unsigned char", "uint8_t") or t.GetName() == "u8"


def slice_summary(valobj, _dict):
    v = _raw(valobj)
    ptr = v.GetChildMemberWithName("ptr")
    n = v.GetChildMemberWithName("len").GetValueAsUnsigned(0)
    if _is_byte(ptr.GetType().GetPointeeType()):
        if n == 0:
            return '""'
        err = lldb.SBError()
        data = v.GetProcess().ReadMemory(ptr.GetValueAsUnsigned(0), min(n, MAX_STRING), err)
        if err.Fail():
            return "len=%d <unreadable>" % n
        return '"' + _escape(data.decode("utf-8", "replace")) + '"' + ("..." if n > MAX_STRING else "")
    return "len=%d" % n


class SliceProvider:
    def __init__(self, valobj, _dict):
        self.valobj = valobj
        self.update()

    def update(self):
        self.ptr = self.valobj.GetChildMemberWithName("ptr")
        self.elem = self.ptr.GetType().GetPointeeType()
        self.size = max(self.elem.GetByteSize(), 1)
        n = self.valobj.GetChildMemberWithName("len").GetValueAsUnsigned(0)
        self.len = 0 if _is_byte(self.elem) else min(n, MAX_CHILDREN)  # 字符串看摘要就够了
        return False

    def num_children(self):
        return self.len

    def has_children(self):
        return self.len > 0

    def get_child_index(self, name):
        try:
            return int(name.lstrip("[").rstrip("]"))
        except ValueError:
            return -1

    def get_child_at_index(self, i):
        if i < 0 or i >= self.len:
            return None
        return self.ptr.CreateChildAtOffset("[%d]" % i, i * self.size, self.elem)


def optional_summary(valobj, _dict):
    v = _raw(valobj)
    has = v.GetChildMemberWithName("has")
    if not has.IsValid():  # ?*T：可以为空的指针（调试信息里包成 { ptr }）
        ptr = v.GetChildMemberWithName("ptr")
        p = ptr if ptr.IsValid() else v
        if p.GetValueAsUnsigned(0) == 0:
            return "null"
        return (p.GetValue() or None) if ptr.IsValid() else None
    if not has.GetValueAsUnsigned(0):
        return "null"
    val = v.GetChildMemberWithName("value")
    return val.GetSummary() or val.GetValue() or ""


class OptionalProvider:
    def __init__(self, valobj, _dict):
        self.valobj = valobj
        self.update()

    def update(self):
        has = self.valobj.GetChildMemberWithName("has")
        ptr = self.valobj.GetChildMemberWithName("ptr")  # ?*T：展开它指着的
        if ptr.IsValid():
            self.value = ptr if ptr.GetValueAsUnsigned(0) else None
        else:
            self.value = self.valobj.GetChildMemberWithName("value") if has.IsValid() and has.GetValueAsUnsigned(0) else None
        return False

    def num_children(self):
        return self.value.GetNumChildren() if self.value is not None else 0

    def has_children(self):
        return self.num_children() > 0

    def get_child_index(self, name):
        return self.value.GetIndexOfChildWithName(name) if self.value is not None else -1

    def get_child_at_index(self, i):
        return self.value.GetChildAtIndex(i) if self.value is not None else None


# 错误名字表的地址：程序里的 bs_debug_error_names（指向按编号排的 C 字符串；它没有调试信息，按符号表找）
def _error_table(target, process):
    err = lldb.SBError()
    for ctx in target.FindSymbols("bs_debug_error_names"):
        addr = ctx.GetSymbol().GetStartAddress().GetLoadAddress(target)
        if addr != lldb.LLDB_INVALID_ADDRESS:
            table = process.ReadPointerFromMemory(addr, err)
            if err.Success() and table:
                return table
    return 0


def _error_name(valobj, code):
    target, process = valobj.GetTarget(), valobj.GetProcess()
    table = _error_table(target, process)
    if not table:
        return "error #%d" % code
    err = lldb.SBError()
    entry = process.ReadPointerFromMemory(table + 8 * code, err)
    if err.Fail() or entry == 0:
        return "error #%d" % code
    name = process.ReadCStringFromMemory(entry, 256, err)
    return "error." + name if err.Success() and name else "error #%d" % code


# 错误集是枚举（成员叫 error.名字）：直接给枚举名；不是时是空
def _enum_error_name(v):
    s = v.GetValue()
    return s if s and s.startswith("error.") else None


def error_union_summary(valobj, _dict):
    v = _raw(valobj)
    err = v.GetChildMemberWithName("err")
    if not err.IsValid():  # !void：就是错误编号
        code = v.GetValueAsUnsigned(0)
        return "ok" if code == 0 else (_enum_error_name(v) or _error_name(v, code))
    code = err.GetValueAsUnsigned(0)
    if code:
        return _enum_error_name(err) or _error_name(v, code)
    val = v.GetChildMemberWithName("value")
    if not val.IsValid():  # !void：没出错
        return "ok"
    return val.GetSummary() or val.GetValue() or ""


class ErrorUnionProvider:
    def __init__(self, valobj, _dict):
        self.valobj = valobj
        self.update()

    def update(self):
        err = self.valobj.GetChildMemberWithName("err")
        self.value = self.valobj.GetChildMemberWithName("value") if err.IsValid() and err.GetValueAsUnsigned(0) == 0 else None
        return False

    def num_children(self):
        return self.value.GetNumChildren() if self.value is not None else 0

    def has_children(self):
        return self.num_children() > 0

    def get_child_index(self, name):
        return self.value.GetIndexOfChildWithName(name) if self.value is not None else -1

    def get_child_at_index(self, i):
        return self.value.GetChildAtIndex(i) if self.value is not None else None


def _active(v):
    tag = v.GetChildMemberWithName("tag").GetValue() or ""
    payload = v.GetChildMemberWithName("payload")
    member = payload.GetChildMemberWithName(tag) if payload.IsValid() and tag else None
    return tag, member if member is not None and member.IsValid() else None


def union_summary(valobj, _dict):
    tag, member = _active(_raw(valobj))
    if member is None:
        return "." + tag
    shown = member.GetSummary() or member.GetValue()
    return ".%s = %s" % (tag, shown) if shown else "." + tag


class UnionProvider:
    def __init__(self, valobj, _dict):
        self.valobj = valobj
        self.update()

    def update(self):
        _, self.member = _active(self.valobj)
        return False

    def num_children(self):
        return 1 if self.member is not None else 0

    def has_children(self):
        return self.member is not None

    def get_child_index(self, name):
        return 0 if self.member is not None and name == self.member.GetName() else -1

    def get_child_at_index(self, i):
        return self.member if i == 0 else None


def bf16_summary(valobj, _dict):
    raw = _raw(valobj)
    field = raw.GetChildMemberWithName("bits")
    if field.IsValid():
        bits = field.GetValueAsUnsigned()
    else:
        bits = raw.GetData().GetUnsignedInt16(lldb.SBError(), 0)
    return "%.8g" % struct.unpack("<f", struct.pack("<I", bits << 16))[0]


def decimal_summary(valobj, _dict):
    raw = _raw(valobj)
    words = []
    i = 0
    while True:
        w = raw.GetChildMemberWithName("w%d" % i)
        if not w.IsValid():
            break
        words.append(w.GetValueAsUnsigned())
        i += 1
    if not words:
        return None
    n = 64 * len(words)
    bits = sum(w << (64 * k) for k, w in enumerate(words))
    coef = bits & ((1 << (n - 8)) - 1)
    scale = (bits >> (n - 8)) & 0x7F
    neg = (bits >> (n - 1)) & 1 and coef != 0
    digits = str(coef).rjust(scale + 1, "0")
    text = digits if scale == 0 else digits[:-scale] + "." + digits[-scale:]
    return ("-" if neg else "") + text


def fixed_summary(valobj, _dict):
    import re
    m = re.match(r"#Fixed\(([iu])(\d+), ?(\d+)\)", valobj.GetType().GetName())
    if not m:
        return None
    raw_v = _raw(valobj).GetChildMemberWithName("raw")
    raw = raw_v.GetValueAsSigned() if m.group(1) == "i" else raw_v.GetValueAsUnsigned()
    from fractions import Fraction
    return str(float(Fraction(raw, 1 << int(m.group(3)))))


# ---------------------------------------------------------------- std 的容器（同 CodeLLDB、rust-analyzer 给 Vec / VecDeque / HashMap 的）
# 类型名是全名（std.core.collections.list.List(i32)）：按名字的正则认，老的 LLDB 也行。子项按逻辑上的样子给：
# List 是 items 里装着的那些（List(u8) 摘要是字符串），Deque 从头到尾按顺序（不是缓冲区里的样子），HashMap 只列有东西的格子
# （[键] = 值），Set 列键；SortedMap、SortedSet 照键的次序走一遍树；Atomic 显示里面的值


def _slice_parts(s):
    ptr = s.GetChildMemberWithName("ptr")
    return ptr, ptr.GetType().GetPointeeType(), s.GetChildMemberWithName("len").GetValueAsUnsigned(0)


def list_summary(valobj, _dict):
    items = _raw(valobj).GetChildMemberWithName("items")
    return slice_summary(items, _dict)


class ListProvider:
    def __init__(self, valobj, _dict):
        self.valobj = valobj
        self.update()

    def update(self):
        self.inner = SliceProvider(_raw(self.valobj).GetChildMemberWithName("items"), None)
        return False

    def num_children(self):
        return self.inner.num_children()

    def has_children(self):
        return self.inner.has_children()

    def get_child_index(self, name):
        return self.inner.get_child_index(name)

    def get_child_at_index(self, i):
        return self.inner.get_child_at_index(i)


def deque_summary(valobj, _dict):
    return "len=%d" % _raw(valobj).GetChildMemberWithName("count").GetValueAsUnsigned(0)


class DequeProvider:
    def __init__(self, valobj, _dict):
        self.valobj = valobj
        self.update()

    def update(self):
        v = _raw(self.valobj)
        self.ptr, self.elem, self.cap = _slice_parts(v.GetChildMemberWithName("buf"))
        self.size = max(self.elem.GetByteSize(), 1)
        self.head = v.GetChildMemberWithName("head").GetValueAsUnsigned(0)
        self.len = min(v.GetChildMemberWithName("count").GetValueAsUnsigned(0), MAX_CHILDREN) if self.cap else 0
        return False

    def num_children(self):
        return self.len

    def has_children(self):
        return self.len > 0

    def get_child_index(self, name):
        try:
            return int(name.lstrip("[").rstrip("]"))
        except ValueError:
            return -1

    def get_child_at_index(self, i):
        if i < 0 or i >= self.len:
            return None
        at = (self.head + i) & (self.cap - 1)  # 容量是 2 的幂，下标按位与回绕（同 deque.bsl）
        return self.ptr.CreateChildAtOffset("[%d]" % i, at * self.size, self.elem)


def _map_of(valobj):
    v = _raw(valobj)
    inner = v.GetChildMemberWithName("map")  # Set(K) 包着一个 HashMap(K, Nothing)，SortedSet 同
    return inner if inner.IsValid() else v


def map_summary(valobj, _dict):
    return "len=%d" % _map_of(valobj).GetChildMemberWithName("count").GetValueAsUnsigned(0)


# 一项显示成的子项：[键] = 值；集合的是 [第几个] = 键
def _entry_child(e, i, is_set):
    key = e.GetChildMemberWithName("key")
    if is_set:
        return key.CreateValueFromData("[%d]" % i, key.GetData(), key.GetType())
    value = e.GetChildMemberWithName("value")
    shown = key.GetSummary() or key.GetValue() or "?"
    return value.CreateValueFromData("[%s]" % shown, value.GetData(), value.GetType())


class MapProvider:
    """有东西的格子：控制字节的最高位是 0（空 0x80、删过 0xfe；hash_map.bsl）。HashMap 的子项名是键、值是值，Set 的是键"""

    def __init__(self, valobj, _dict):
        self.valobj = valobj
        self.update()

    def update(self):
        m = _map_of(self.valobj)
        self.is_set = m.GetID() != _raw(self.valobj).GetID()
        ctrl_ptr, _, groups = _slice_parts(m.GetChildMemberWithName("ctrl"))
        self.slots, self.entry, n = _slice_parts(m.GetChildMemberWithName("slots"))
        self.size = max(self.entry.GetByteSize(), 1)
        self.full = []
        err = lldb.SBError()
        data = m.GetProcess().ReadMemory(ctrl_ptr.GetValueAsUnsigned(0), groups * 8, err) if groups else b""
        if err.Success() or not groups:
            for i, b in enumerate(bytearray(data[:n])):
                if b & 0x80 == 0:
                    self.full.append(i)
                    if len(self.full) >= MAX_CHILDREN:
                        break
        return False

    def num_children(self):
        return len(self.full)

    def has_children(self):
        return bool(self.full)

    def get_child_index(self, _name):
        return -1

    def get_child_at_index(self, i):
        if i < 0 or i >= len(self.full):
            return None
        return _entry_child(self.slots.CreateChildAtOffset("e", self.full[i] * self.size, self.entry), i, self.is_set)


class SortedProvider:
    """SortedMap 的一项项，照键的次序：节点里 len 项，不是叶子的后面跟着 len + 1 个孩子的地址（sorted_map.bsl 的 Node、Inner）"""

    def __init__(self, valobj, _dict):
        self.valobj = valobj
        self.update()

    def update(self):
        m = _map_of(self.valobj)
        self.is_set = m.GetID() != _raw(self.valobj).GetID()
        self.items = []
        root = m.GetChildMemberWithName("root")
        if root.GetNumChildren() == 1 and not root.GetType().IsPointerType():  # ?*Node 是装着一个指针的结构体
            root = root.GetChildAtIndex(0)
        if root.GetValueAsUnsigned(0):
            self._walk(m, root.Dereference(), 0)
        return False

    def _walk(self, m, node, depth):
        if depth > 32 or len(self.items) >= MAX_CHILDREN:
            return
        n = node.GetChildMemberWithName("len").GetValueAsUnsigned(0)
        items = node.GetChildMemberWithName("items")
        kids = None
        if not node.GetChildMemberWithName("leaf").GetValueAsUnsigned(1):
            err = lldb.SBError()
            word = m.GetProcess().GetAddressByteSize()
            at = node.GetLoadAddress() + node.GetType().GetByteSize()
            data = m.GetProcess().ReadMemory(at, (n + 1) * word, err)
            if not err.Success():
                return
            kids = [int.from_bytes(data[i * word:(i + 1) * word], "little") for i in range(n + 1)]
        for i in range(n + 1):
            if kids:
                self._walk(m, node.CreateValueFromAddress("kid", kids[i], node.GetType()), depth + 1)
            if i < n and len(self.items) < MAX_CHILDREN:
                self.items.append(items.GetChildAtIndex(i))

    def num_children(self):
        return len(self.items)

    def has_children(self):
        return bool(self.items)

    def get_child_index(self, _name):
        return -1

    def get_child_at_index(self, i):
        if i < 0 or i >= len(self.items):
            return None
        return _entry_child(self.items[i], i, self.is_set)


def atomic_summary(valobj, _dict):
    raw = _raw(valobj).GetChildMemberWithName("raw")
    return raw.GetSummary() or raw.GetValue() or ""


# 名字的正则（不写反斜杠：. 写成 [.]、( 写成 [(]）→ 摘要、子项
CONTAINERS = (
    ("^std[.]core[.]collections[.]list[.]List[(]", "list_summary", "ListProvider"),
    ("^std[.]core[.]collections[.]deque[.]Deque[(]", "deque_summary", "DequeProvider"),
    ("^std[.]core[.]collections[.]hash_map[.](HashMap|Set)[(]", "map_summary", "MapProvider"),
    ("^std[.]core[.]collections[.]sorted_map[.](SortedMap|SortedSet)[(]", "map_summary", "SortedProvider"),
    ("^std[.]core[.]atomic[.]Atomic[(]", "atomic_summary", None),
)


# 识别函数、格式化、子项，和老的 LLDB 里退回用的类型名的正则（不写反斜杠：LLDB 命令行里引号中的反斜杠各版本不一样）
KINDS = (
    ("is_slice", "slice_summary", "SliceProvider", "^[[](:0)?[]]"),  # []T、[:0]T（数组 [3]T 不算）
    ("is_optional", "optional_summary", "OptionalProvider", "^[?]"),
    ("is_error_union", "error_union_summary", "ErrorUnionProvider", "!"),
    ("is_union", "union_summary", "UnionProvider", None),  # 名字是用户起的，没法按名字认
)


def __lldb_init_module(debugger, _dict):
    m = __name__
    interp = debugger.GetCommandInterpreter()

    def run(command):
        result = lldb.SBCommandReturnObject()
        interp.HandleCommand(command, result)
        return result.Succeeded()

    # 新的 LLDB（16 起）按类型的样子认（--recognizer-function）；老的没有这个选项（CLion 带的是 JetBrains 改的 LLDB 9，
    # 每条都报 unknown or ambiguous option），退回按类型名的正则认，带标签的联合在老的 LLDB 里照原样显示
    by_shape = run("type summary add --expand --recognizer-function %s.is_slice -F %s.slice_summary -w %s" % (m, m, CATEGORY))
    for recognizer, summary, provider, regex in KINDS:
        if by_shape:
            match = "--recognizer-function %s.%s" % (m, recognizer)
        elif regex:
            match = "-x '%s'" % regex
        else:
            continue
        run("type summary add --expand %s -F %s.%s -w %s" % (match, m, summary, CATEGORY))
        run("type synthetic add %s -l %s.%s -w %s" % (match, m, provider, CATEGORY))
    run("type summary add -v -F %s.bf16_summary -w %s bf16" % (m, CATEGORY))
    run("type summary add -F %s.decimal_summary -w %s d64 d128 d256 d512" % (m, CATEGORY))  # 十进制
    run("type summary add -x -F %s.fixed_summary -w %s '^#Fixed'" % (m, CATEGORY))  # 定点  # -v：不打 lldb 自己的值（__bf16 它只会打成十六进制）
    for regex, summary, provider in CONTAINERS:  # 有子项的展开着显示；Atomic 只显示里面的值
        run("type summary add %s-x '%s' -F %s.%s -w %s" % ("--expand " if provider else "", regex, m, summary, CATEGORY))
        if provider:
            run("type synthetic add -x '%s' -l %s.%s -w %s" % (regex, m, provider, CATEGORY))
    run("type category enable %s" % CATEGORY)
