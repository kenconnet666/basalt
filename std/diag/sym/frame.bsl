// 调用栈里的一帧（符号读取的统一结果：PDB、DWARF 都给这个）
import std.core.collections.{RawList};

// 只存在于调试信息里。状态号的作用域是对应协程的恢复函数。

pub const Frame = struct {
    func: []const u8 = "",
    file: []const u8 = "",
    line: u32 = 0, // 0 = 没有行号
    site: usize = 0, // 内联调用在调试记录中的偏移。0 表示包含它的实体函数。
    inlined: bool = false, // 这一层是内联进去的函数（它的位置在 file:line，它的调用者在下一帧）
    declared: u32 = 0 // 内联的：这个函数声明在第几行（还在那一行的是在放参数）；0 是不知道
};

// 编译器造的转接函数（给 C 的入口、*fn 的转接，selfhost/llvm/cabi.bsl 的 c_thunk）没有对应的源码：和它转接的函数在一起时去掉这一层，
// 只剩它时留着名字。frames 从 first 起是同一个地址的各层
pub fn drop_thunks(frames: *RawList(Frame), first: usize) void {
    const mark = "[thunk] ";
    var n = first;
    for i in [first..frames.items.len) {
        const f = frames.items[i];
        if (f.func.starts_with(mark)) continue;
        frames.items[n] = f;
        n += 1;
    }
    if (n == first and frames.items.len > first) {
        const only = &frames.items[first];
        only.func = only.func[mark.len..];
        n += 1;
    }
    frames.items = frames.items[0..n];
}

/// 自己占了一层的转接函数：*fn 的 go.cfn（没有行号）、Fn 的 go.fn（行号是它转给的那个的）。写的人没写过它，打栈时略过
/// （运行时那份在 std/diag/runtime/frames.bsl）
pub fn is_thunk(func: []const u8, line: u32) bool {
    return func.ends_with(".fn") or line == 0 and func.ends_with(".cfn");
}

/// 编译器补的、没有源码的一层（给系统的入口包 main 的那个、给 C 的转接，文件记的是 <builtin>）：在栈的中间、底下时不列，
/// 停在它里面的照列。不是 basalt 编的、没有行号的（系统的库）不算
pub fn is_made_up(f: *const Frame) bool {
    return is_thunk(f.func, f.line) or f.line == 0 and f.file.ends_with("<builtin>");
}

// 地址加带符号的字节偏移。调试记录可能来自损坏的文件，禁止回绕到地址空间另一端。
pub fn offset_address(base: u64, delta: i64) ?u64 {
    if (delta < 0) return #checked_sub(base, (0 as u64) -% #bit_cast(u64, delta));
    return #checked_add(base, delta as u64);
}

/// 往定长的缓冲区里接着写（留一个字节给结尾的 0，放不下的截断），给写完以后的长度：没有调试信息的帧的说明（os_describe）不分配内存
pub fn append_text(out: []u8, n: usize, s: []const u8) usize {
    var at = n;
    for c in s {
        if (at + 1 >= out.len) break;
        out[at] = c;
        at += 1;
    }
    return at;
}

/// 接着写 "0x" 和十六进制的数
pub fn append_hex(out: []u8, n: usize, v: u64) usize {
    var digits: [16]u8 = undefined;
    var len: usize = 0;
    var rest = v;
    while (true) {
        digits[len] = "0123456789abcdef"[(rest & 15) as usize];
        len += 1;
        rest >>= 4;
        if (rest == 0) break;
    }
    var at = append_text(out, n, "0x");
    while (len != 0) {
        len -= 1;
        at = append_text(out, at, digits[len .. len + 1]);
    }
    return at;
}

// 类型的描述（PDB 的 TPI、DWARF 的类型 DIE 都给这个；调试器按它显示变量的值）
pub const TypeKind = enum { signed, unsigned, float, boolean, pointer, aggregate, array, enumeration, other };
pub const TypeInfo = struct {
    name: []const u8,
    size: u32,
    kind: TypeKind,
    target: u32 = 0,
    is_reference: bool = false,
    count: u32 = 0 // 数组有几个元素：调试信息里写着的（三维的向量占四个那么大）；0 是没写，照大小算
};
pub const EnumMember = struct { name: []const u8, value: u64 };
/// 函数的签名：返回值的类型号（没有返回值是 null）、各个参数的。都是语言里的类型，怎么传由调用的人照约定分
/// altered：优化把这个函数的参数改过（去掉没用的、把指针换成它指着的值），照上面的类型摆参数调不对。
/// DWARF 里有这个标记（DW_CC_nocall），PDB 没有
pub const Signature = struct { ret: ?u32, params: []u32, altered: bool = false };
/// bit_size 不是 0 的是位域：从 offset 那个字节起的第 bit_offset 位开始，占 bit_size 位
pub const Field = struct { name: []const u8, type_index: u32, offset: u32, bit_size: u8 = 0, bit_offset: u16 = 0 };

/// 断点里写的函数名对不对得上符号名，后面的比前面的对得准。exact：一字不差；tail：是它末尾的几段（"main" 对 "app.main"），
/// 泛型实例的实参不用写（"List.push" 对 "std.core.collections.list.List(i32).push"、"why" 对 "form.why(i32)"）；
/// library：也是末尾的几段，不过那是标准库里的函数（"check" 对 "std.crt.linux.sys.check"）
pub const NameMatch = enum(u8) {
    none,
    library,
    tail,
    exact,

    /// 一路找下来只留对得最准的那一档：这一个不要（no）、和前面留的一起要（also）、前面留的不算了只要它（instead）
    pub fn keep(how: NameMatch, best: *NameMatch) Keep {
        if (how == .none or (how as u8) < (best.* as u8)) return .no;
        const better = (how as u8) > (best.* as u8);
        best.* = how;
        return if (better) .instead else .also;
    }
};

pub const Keep = enum { no, also, instead };

/// 补全函数名：symbol 是程序自己的函数、最后一段（没有实参的）是 typed 开头的，给出最后一段；不是是 null。
/// 泛型的实例（要写实参）、编译器造的、标准库的、C 的（名字里没有模块）不给
pub fn completes(symbol: []const u8, typed: []const u8) ?[]const u8 {
    if (symbol.len == 0 or symbol[0] == '[' or symbol[^1] == ')') return null;
    if (symbol.starts_with("std.")) return null;
    const last = symbol[(symbol.last_index_of(".") ?? return null) + 1 ..]; // 没有点的是 C 的
    return if (last.starts_with(typed)) last else null;
}

pub fn name_match(symbol: []const u8, wanted: []const u8) NameMatch {
    const how = plain_match(symbol, wanted);
    return if (how == .tail and symbol.starts_with("std.")) .library else how;
}

fn plain_match(symbol: []const u8, wanted: []const u8) NameMatch {
    if (symbol == wanted) return if (symbol == "main") .library else .exact; // 光一个 main 是编译器造的 C 入口：有自己写的 app.main 就停在那里
    if (wanted.len == 0 or symbol.len == 0 or symbol[0] == '[') return .none; // [thunk] …：编译器造的转接函数没有源码
    if (is_tail(symbol, wanted)) return .tail;
    var buf: [512]u8 = undefined; // 去掉实参以后再比；更长的名字（实参截短过的）不认
    var n: usize = 0;
    var depth: u32 = 0;
    for ch in symbol {
        if (ch == '(') depth += 1;
        if (depth == 0) {
            if (n == buf.len) return .none;
            buf[n] = ch;
            n += 1;
        }
        if (ch == ')' and depth != 0) depth -= 1;
    }
    if (n == symbol.len) return .none;
    const plain = buf[0..n];
    return if (plain == wanted or is_tail(plain, wanted)) .tail else .none;
}

fn is_tail(symbol: []const u8, wanted: []const u8) bool {
    return symbol.len > wanted.len and symbol.ends_with(wanted) and symbol[symbol.len - wanted.len - 1] == '.';
}

test "转接函数：没有行号的 .cfn、.fn；自己写的叫 cfn 的不算" {
    try #expect(is_thunk("app.go.cfn", 0)
        and is_thunk("app.go.fn", 12)
        and !is_thunk("app.cfn", 3)
        and !is_thunk("app.go", 0));
    try #expect(is_made_up(&.{ .func = "main", .file = "C:/app/<builtin>" })
        and !is_made_up(&.{ .func = "main", .file = "C:/app/main.bsl", .line = 3 }));
    try #expect(!is_made_up(&.{ .func = "ntdll.dll!NtClose" }));
}

test "补全函数名：最后一段的开头；泛型实例、标准库的不给" {
    try #expect(completes("app.add", "ad").! == "add" and completes("app.Node.size", "").! == "size");
    try #expect(completes("app.add", "app") == null and completes("app.twice(i32)", "tw") == null);
    try #expect(completes("std.io.println", "pr") == null and completes("floorf", "fl") == null);
}

test "函数名：全名、末尾几段、泛型实例不写实参" {
    try #expect(name_match("app.main", "app.main") == .exact and name_match("app.main", "main") == .tail);
    try #expect(name_match("main", "main") == .library);
    try #expect(name_match("app.domain", "main") == .none and name_match("[thunk] app.main", "main") == .none);
    try #expect(name_match("form.why(i32)", "why") == .tail and name_match("form.why(i32)", "form.why") == .tail);
    try #expect(name_match("std.list.List(app.Item(u8)).push", "List.push") == .library);
    try #expect(name_match("std.list.List(i32).push", "List(i32).push") == .library);
    try #expect(name_match("app.List(app.Item(u8)).push", "List.push") == .tail);
    // 自己的 check 和标准库里的 check 都对得上时只留自己的
    var best = NameMatch.none;
    try #expect(name_match("std.crt.linux.sys.check", "check").keep(&best) == .instead and best == .library);
    try #expect(name_match("app.check", "check").keep(&best) == .instead and best == .tail);
    try #expect(name_match("std.io.check", "check").keep(&best) == .no
        and name_match("lib.check", "check").keep(&best) == .also);
    try #expect(name_match("std.list.List(i32).push", "pop") == .none and name_match("a.f(\"x\")", "f") == .tail);
}

// 词法块按先序排列，编号从 1 开始，0 是函数本身。坐标相对函数起点，右端不含。
// 变量按块号分组。DWARF 和 CodeView 按同一顺序开闭作用域，不需要递归遍历。
// site 指向函数内去重的被内联函数表。同一函数展开多次，各有独立的块和调用行。
pub const InlineSite = struct { origin: u32, call_line: u32 };
pub const Block = struct { parent: u32 = 0, begin: u64, end: u64, site: ?InlineSite = null };
pub const Scopes = struct {
    blocks: []const Block,
    active: u32 = 0,
    seen: u32 = 0,

    pub const Event = union(enum) { enter: Block, leave: Block };

    pub fn init(blocks: []const Block, extent: u64) !Scopes {
        var active: u32 = 0;
        for block, i in blocks, [0..) {
            if (block.site) |site| if (site.call_line == 0) return error.invalid_range;
            if (block.parent > i or block.begin >= block.end or block.end > extent) return error.invalid_range;
            while (active != block.parent) {
                if (active == 0) return error.invalid_range;
                const last = blocks[active - 1];
                if (block.begin < last.end) return error.invalid_range;
                active = last.parent;
            }
            if (active != 0) {
                const outer = blocks[active - 1];
                if (block.begin < outer.begin or block.end > outer.end) return error.invalid_range;
            }
            active = (i + 1) as u32;
        }
        return .{ .blocks };
    }

    // 按递增的指令位置查询最内层词法块。调用前后的 seen 界定本次经过的所有块，
    // 同地址开始的多层内联也逐一访问。和按变量编号遍历的 next 使用不同实例。
    pub fn at(self: *Scopes, offset: u64) u32 {
        while (self.seen < self.blocks.len and self.blocks[self.seen].begin <= offset) {
            self.seen += 1;
            self.active = self.seen;
        }
        while (self.active != 0 and self.blocks[self.active - 1].end <= offset) {
            self.active = self.blocks[self.active - 1].parent;
        }
        return self.active;
    }

    // 每次只发一个事件。到达变量所属的块时返回 null，末尾传 null 收齐各层的结束记录。
    pub fn next(self: *Scopes, target: ?u32) !?Event {
        if (target != null) {
            if (target < self.seen or target > self.blocks.len) return error.invalid_range;
            if (target == self.seen) return null;
            const block = self.blocks[self.seen];
            if (self.active == block.parent) {
                self.seen += 1;
                self.active = self.seen;
                return .{ .enter = block };
            }
        } else {
            if (self.seen != self.blocks.len) return error.invalid_range;
            if (self.active == 0) return null;
        }
        const last = self.blocks[self.active - 1];
        self.active = last.parent;
        return .{ .leave = last };
    }
};
