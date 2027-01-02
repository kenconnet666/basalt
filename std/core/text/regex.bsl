//*
正则（std.md 第 5 节，自己写，参考 RE2 / Rust 的 regex）：线性时间，不做反向引用和环视。

    var re = try regex.compile(a, "([a-z]+)@([a-z]+)\\.com");
    // 用完后调用 re.deinit()，提前返回也要释放。
    if (re.find(text)) |m| io.println($"{m[1]} 在 {m[2]}");   // m[0] 是整个；第几组没参与匹配的是空的（分得清的写 m.get(1)）

写法（按 UTF-8 的码点，同 RE2）：字面（含非 ASCII 的）、.（除了 \n 的任何码点）、[abc] [^a-z] [α-ω]、
\d \w \s \D \W \S（只算 ASCII，同 RE2；[] 里也能写）、\p{L} \p{Lu} \pL \p{Greek} \p{Any} \P{…}（一般类别、文字的名字，[] 里也行）、
\x{1F600} \xHH、\n \t \r、\. 这样的标点转义、* + ? {m} {m,} {m,n}（贪婪；后面跟 ? 是懒的）、|、( )（捕获）、(?: )、^ $、\b（ASCII 的单词边界）、
命名的分组 (?P<name> ) / (?<name> )（re.group_index("name") 给出第几组）、
标志（同 RE2）：(?i) 不分大小写、(?m) 让 ^ $ 也认每一行的开头结尾、(?s) 让 . 也认 \n；能合着写 (?im)，- 后面的是关掉 (?i-m)，管到所在的组结尾，(?i: ) 只管这一组。
(?i) 按 Unicode 的一对一大小写折叠（同 RE2：k 也认 K 和 开尔文符号 K，ß 这类折成几个字的不算），字符类、\p{…} 也一样。
匹配取最左、优先级最高的（同 Perl）；. 和字符类只认合法的 UTF-8。
怎么跑：解析成语法树，编成按字节走的 NFA 指令，正着、倒着各一份（字符类按 UTF-8 拆成字节区间的序列、插进前缀树，相同的末字节共用）。
find 先用懒 DFA（状态是还活着的指令的有序列表，用到才建，转移缓存起来）往前找到匹配的结尾，再用倒着那份的 DFA 往回找开头，
有捕获组时才在匹配的那一段上跑 Pike VM；matches / is_match 只用 DFA。DFA 的缓存超过 2 MB 就清掉接着跑，一次匹配里清得太勤就改用 Pike VM。
边界：写法错返回 error.syntax，编出来超过 10 万条指令返回 error.too_big；{m,n} 的 n 最多 1000；
Regex 里放着跑的时候用的内存（DFA 的缓存会长，用 compile 给的分配器），同一个 Regex 不要几个线程同时用。
写法是常量时用 compile_static：编译期就编好（写法错是编译错误，指到字面量里那个字节），程序是常量数组，跑的时候只分配匹配用的内存。
*//

import std.core.collections;
import std.core.fmt;
import std.core.io;
import std.core.mem;
import std.core.text;

const none: usize = ~(0 as usize);
const nil: u32 = 0xFFFFFFFF;
const inf: u32 = 0xFFFFFFFF; // 重复次数不限
const max_cp: u32 = 0x10FFFF;
const max_inst: usize = 100000;

const Range = text.Range;

// 一次匹配：整个的 [start, end)，m[i] 是第 i 组的文字（0 是整个；没参与匹配的组是空的），m.get(i) 没参与匹配的是 null。
// slots 指着 Regex 里的内存：同一个 Regex 下一次匹配以前有效
pub const Match = struct {
    start: usize,
    end: usize,
    slots: []const usize, // 每组两个：开始、结束（没有是 none）
    text: []const u8 = "", // 在哪段文字里找的

    pub fn operator[](self: Match, i: usize) []const u8 {
        return self.get(i) ?? "";
    }

    @also_called("capture", "captures", "group")
    pub fn get(self: Match, i: usize) ?[]const u8 {
        return self.get_in(self.text, i);
    }

    /// 同 get，文字自己给（s 是当初找的那段，或者它的一份拷贝）
    pub fn get_in(self: Match, s: []const u8, i: usize) ?[]const u8 {
        if (2 * i + 1 >= self.slots.len) return null;
        const a = self.slots[2 * i];
        const b = self.slots[2 * i + 1];
        if (a == none or b == none) return null;
        return s[a..b];
    }
};

// ---------------------------------------------------------------- 编出来的程序

const Op = enum(u8) { byte, range, class, split, jmp, save, match, bol, eol, line_start, line_end, word_b };

// byte 的 a 是字节；range 的 a..b 是字节区间（a > b 时什么都不匹配）；class 的 a 是位图的下标；
// split 的 a、b 是两个去处（a 优先）；jmp 的 a；save 的 a 是槽
const Inst = struct { op: Op, a: u32 = 0, b: u32 = 0 };

// 字节的集合：256 位的位图（ASCII 的字符类、\d 这些）
const Class = struct {
    bits: [4]u64 = .{ 0, 0, 0, 0 },

    fn set(self: *Class, c: u8) void {
        self.bits[(c >> 6) as usize] |= (1 as u64) << ((c & 63) as u6);
    }
    fn has(self: *const Class, c: u8) bool {
        return (self.bits[(c >> 6) as usize] >> ((c & 63) as u6)) & 1 != 0;
    }
    fn range(self: *Class, lo: u8, hi: u8) void {
        var c = lo as u32;
        while (c <= hi as u32) : (c += 1) self.set(c as u8);
    }
};

fn accepts(ins: Inst, classes: []const Class, c: u8) bool {
    if (ins.op == .byte) return c == ins.a as u8;
    if (ins.op == .range) return c as u32 >= ins.a and c as u32 <= ins.b;
    if (ins.op == .class) return classes[ins.a as usize].has(c);
    return false;
}

fn is_word(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

// ---------------------------------------------------------------- Regex

pub const Regex = struct {
    a: mem.Allocator,
    prog: []const Inst, // 正着的（带 save）
    rprog: []const Inst, // 倒着的（没有 save，^ $ 对调）
    classes: []const Class,
    owned: bool, // 程序是 compile 分配的（compile_static 的是常量）
    groups: usize, // 含第 0 组
    names: []const GroupName, // 命名的分组
    fwd: Dfa, // 找结尾：碰到 match 丢掉优先级更低的
    all: Dfa, // 整串匹配：全留着
    rev: Dfa, // 倒着找开头：全留着、取最远的
    // Pike VM 的线程表（两份轮流用）和每个线程的槽；ints / slots 是下面这些切片的两块底子
    ints: []u32,
    slots: []usize,
    cur: []u32,
    nxt: []u32,
    mark: []u32, // 指令最后一次加进哪一步的表（去重）
    slots_cur: []usize,
    slots_nxt: []usize,
    best: []usize,
    stack: []u32,
    stack_slots: []usize,

    pub fn deinit(self: *Regex) void {
        const a = self.a;
        self.fwd.deinit(a);
        self.all.deinit(a);
        self.rev.deinit(a);
        if (self.owned) {
            mem.free(a, self.prog);
            mem.free(a, self.rprog);
            mem.free(a, self.classes);
            for n in self.names { mem.free(a, n.name); }
            mem.free(a, self.names);
        }
        mem.free(a, self.ints);
        mem.free(a, self.slots);
    }

    // 命名的分组是第几组（m.get(i) 用）；没有这个名字是 null
    pub fn group_index(self: *const Regex, name: []const u8) ?usize {
        for n in self.names {
            if (n.name == name) return n.index as usize;
        }
        return null;
    }

    // 整个 s 都匹配吗（只认从开头到结尾的匹配：`a|ab` 对 "ab" 是 true）
    pub fn matches(self: *Regex, s: []const u8) bool {
        const end = self.all.forward(self.a, s, 0, true, false) catch return self.run(s, 0, true, true) != null;
        return end == s.len;
    }

    // s 里有没有匹配（不要位置，最快）
    pub fn is_match(self: *Regex, s: []const u8) bool {
        const end = self.fwd.forward(self.a, s, 0, false, true) catch return self.run(s, 0, false, false) != null;
        return end != none;
    }

    pub fn find(self: *Regex, s: []const u8) ?Match {
        return self.find_at(s, 0);
    }

    // 从 from 起找第一个匹配
    pub fn find_at(self: *Regex, s: []const u8, from: usize) ?Match {
        if (from > s.len) return null;
        const end = self.fwd.forward(self.a, s, from, false, false) catch return self.run(s, from, false, false);
        if (end == none) return null;
        const start = self.rev.backward(self.a, s, end, from) catch return self.run(s, from, false, false);
        if (start == none) return self.run(s, from, false, false); // 不会走到：两边对不上时照 Pike VM
        if (self.groups == 1) {
            self.best[0] = start;
            self.best[1] = end;
            return Match{ .start, .end, .slots = self.best[0..2], .text = s };
        }
        return self.run(s, start, true, false); // 有捕获组：只在 [start, …) 上跑 Pike VM
    }

    // Pike VM：按位置一步一步往前，每步的线程表按优先级排；遇到 match 记下、比它优先级低的不再跑。
    // anchored 时只从 from 开始；full 时只认在结尾的 match
    fn run(self: *Regex, s: []const u8, from: usize, anchored: bool, full: bool) ?Match {
        const ns = 2 * self.groups;
        var ncur: usize = 0;
        var found = false;
        for *m in self.mark { m.* = 0xFFFFFFFF; }
        var pos = from;
        var step: u32 = 0;
        while (true) : (step += 1) {
            if (!found and (!anchored or pos == from)) { // 这个位置开始一个新线程（优先级最低）
                const base = self.stack_slots[0..ns];
                for *x in base { x.* = none; }
                ncur = self.add(self.cur, self.slots_cur, ncur, 0, base, s, pos, step);
            }
            if (ncur == 0) break;
            var nnext: usize = 0;
            const c: u8 = if (pos < s.len) s[pos] else 0;
            var i: usize = 0;
            while (i < ncur) : (i += 1) {
                const pc = self.cur[i];
                const ts = self.slots_cur[i * ns .. (i + 1) * ns];
                const ins = self.prog[pc as usize];
                if (ins.op == .match) {
                    if (!full or pos == s.len) {
                        copy_slots(self.best[0..ns], ts);
                        found = true;
                        break; // 优先级更低的线程丢掉
                    }
                    continue;
                }
                if (pos < s.len and accepts(ins, self.classes, c))
                    nnext = self.add(self.nxt, self.slots_nxt, nnext, pc + 1, ts, s, pos + 1, step + 1);
            }
            if (pos >= s.len) break;
            const tl = self.cur;
            self.cur = self.nxt;
            self.nxt = tl;
            const sl = self.slots_cur;
            self.slots_cur = self.slots_nxt;
            self.slots_nxt = sl;
            ncur = nnext;
            pos += 1;
            if (ncur == 0 and (found or anchored)) break;
        }
        if (!found) return null;
        return Match{ .start = self.best[0], .end = self.best[1], .slots = self.best[0..ns], .text = s };
    }

    // 把从 pc 开始的线程加进表（顺着 jmp / split / save / 断言走到消耗字节或 match 的指令，用显式的栈）
    fn add(
        self: *Regex, list: []u32, slots: []usize, n_in: usize, pc0: u32, ts: []const usize, s: []const u8, pos: usize,
        step: u32
    ) usize {
        const ns = 2 * self.groups;
        var n = n_in;
        var sp: usize = 1;
        self.stack[0] = pc0;
        copy_slots(self.stack_slots[ns .. 2 * ns], ts);
        while (sp > 0) {
            sp -= 1;
            const pc = self.stack[sp];
            // 栈上第 k 个的槽在 stack_slots 的第 k+1 段（第 0 段留给 run 的初始槽）；压栈正好压在弹出的这段上时是自己拷给自己
            const my = self.stack_slots[(sp + 1) * ns .. (sp + 2) * ns];
            if (self.mark[pc as usize] == step) continue;
            self.mark[pc as usize] = step;
            const ins = self.prog[pc as usize];
            switch (ins.op) {
                .jmp => self.push(&sp, ins.a, my),
                .split => { // b 先压、a 后压：a 先跑（优先）
                    self.push(&sp, ins.b, my);
                    self.push(&sp, ins.a, my);
                },
                .save => {
                    self.push(&sp, pc + 1, my);
                    self.stack_slots[sp * ns + ins.a as usize] = pos; // 刚压的那个在第 sp 段
                },
                .bol => {
                    if (pos == 0) self.push(&sp, pc + 1, my);
                },
                .eol => {
                    if (pos == s.len) self.push(&sp, pc + 1, my);
                },
                .line_start => {
                    if (pos == 0 or s[pos - 1] == '\n') self.push(&sp, pc + 1, my);
                },
                .line_end => {
                    if (pos == s.len or s[pos] == '\n') self.push(&sp, pc + 1, my);
                },
                .word_b => {
                    const before = pos > 0 and is_word(s[pos - 1]);
                    const after = pos < s.len and is_word(s[pos]);
                    if (before != after) self.push(&sp, pc + 1, my);
                },
                else => {
                    list[n] = pc;
                    copy_slots(slots[n * ns .. (n + 1) * ns], my);
                    n += 1;
                },
            }
        }
        return n;
    }

    fn push(self: *Regex, sp: *usize, pc: u32, from: []const usize) void {
        const ns = 2 * self.groups;
        self.stack[sp.*] = pc;
        copy_slots(self.stack_slots[(sp.* + 1) * ns .. (sp.* + 2) * ns], from);
        sp.* += 1;
    }
};

fn copy_slots(dst: []usize, src: []const usize) void {
    for x, i in src, [0..) { dst[i] = x; }
}

/// 写法哪里不对：第几个字节、是什么。直接印出来是 "missing closing ) (at 4)"
pub const Wrong = struct {
    at: usize,
    what: []const u8,

    pub fn format(self: Wrong, w: io.Writer) !void {
        try w.print($"{self.what} (at {self.at})");
    }
};

/// 人写的正则编不过（compile 给 error.syntax）时问它：哪里不对、是什么，好照样说给人听；写得对的是 null
///     var re = regex.compile(a, text) catch { cli.fail($"{text}: {regex.problem(text).!}"); };
@also_called("explain", "diagnose", "validate", "error_message")
pub fn problem(pattern: []const u8) ?Wrong {
    var b = Builder.init(mem.c_allocator());
    defer b.deinit();
    b.build(pattern) catch |e| return if (e == error.too_big) .{
        .at = 0,
        .what = "too big: it compiles to more than 100000 steps"
    }
        else .{ .at = b.parser.at, .what = b.parser.what };
    return null;
}

/// 一段字照原样找：里面的 . * ( 这些都加上反斜杠。从 a 分配
@also_called("quote", "quote_meta", "escape_literal")
pub fn escape(a: mem.Allocator, s: []const u8) []u8 {
    var out = collections.RawList(u8){};
    for c in s {
        if (c in "\\.+*?()|[]{}^$#&-~") out.push(a, '\\');
        out.push(a, c);
    }
    return out.to_owned_slice(a);
}

/// 编译一个正则；用完 deinit。写错了是 error.syntax，附着在第几个字、为什么（写死的写法编译时就报）
pub fn compile(a: mem.Allocator, @checked(mistake) pattern: []const u8) !Regex {
    var b = Builder.init(a);
    defer b.deinit();
    b.build(pattern) catch |e| {
        errdefer if (e == error.syntax) attach(&b.parser);
        return e;
    };
    const prog = try b.prog.to_owned();
    errdefer mem.free(a, prog);
    const rprog = try b.rprog.to_owned();
    errdefer mem.free(a, rprog);
    const classes = try b.classes.to_owned();
    errdefer mem.free(a, classes);
    const names = mem.alloc(a, GroupName, b.parser.names.len());
    for n, i in b.parser.names.items, [0..) { names[i] = .{ .name = mem.dupe(a, u8, n.name), .index = n.index }; }
    errdefer free_names(a, names);
    return from_program(a, prog, rprog, classes, names, b.parser.groups + 1, true);
}

fn attach(p: *const Parser) void {
    var buf: [200]u8 = undefined;
    const why = fmt.buf_print(&buf, $"column {text.count(p.p[0..#min(p.at, p.p.len)]) + 1}: {p.what}") catch p.what;
    bs_error_about(why.ptr, why.len);
}

extern fn bs_error_about(words: [*]const u8, n: usize) void; // std.diag 的 error_about（这里在它下面，不依赖它）

// compile 收到编译期就知道的写法时当场查（@checked）：只解析、不编，缓冲是固定大小的（编译期不能经接口要内存）。
// 装不下的当没问题，跑的时候再说
fn mistake(pattern: []const u8) ?[]const u8 {
    #eval_quota(200000000);
    var nodes: [1024]Node = undefined;
    var kids: [1024]u32 = undefined;
    var ranges: [4096]Range = undefined;
    var scratch: [256]u32 = undefined;
    var tmp: [4096]Range = undefined;
    var set: [4096]Range = undefined;
    var names: [64]GroupName = undefined;
    @allow(.deinit)
    var p = Parser{
        .p = pattern,
        .nodes = Vec(Node).fixed(nodes[0..]),
        .kids = Vec(u32).fixed(kids[0..]),
        .ranges = Vec(Range).fixed(ranges[0..]),
        .scratch = Vec(u32).fixed(scratch[0..]),
        .tmp = Vec(Range).fixed(tmp[0..]),
        .set = Vec(Range).fixed(set[0..]),
        .names = Vec(GroupName).fixed(names[0..])
    };
    _ = p.whole(pattern) catch |e| return if (e == error.syntax) p.what else null;
    return null;
}

fn free_names(a: mem.Allocator, names: []GroupName) void {
    for n in names { mem.free(a, n.name); }
    mem.free(a, names);
}

//*
写法是常量的正则：编译期编好（程序、字符类做成常量数组），写法错、太大是编译错误；跑的时候只分配匹配用的内存，用完照样 deinit。
编译期的缓冲有上限（指令 8192 条一份、字符类的区间 4096 段），装不下时改用 compile
*//
pub fn compile_static(a: mem.Allocator, comptime pattern: []const u8) Regex {
    const sp = comptime static_program(pattern);
    if (sp.bad_at != none)
        #compile_error_at(
            pattern, sp.bad_at,
            if (sp.too_big) "regex: too big to compile at compile time (use regex.compile)"
                else comptime $"regex: {sp.what}"
        );
    return from_program(a, sp.prog, sp.rprog, sp.classes, sp.names, sp.groups, false);
}

// 编译期编好的程序（compile_static 用）；写法错时 bad_at 是出错的字节
const Static = struct {
    prog: []const Inst,
    rprog: []const Inst,
    classes: []const Class,
    names: []const GroupName,
    groups: u32,
    bad_at: usize,
    what: []const u8 = "",
    too_big: bool,
};

// 在编译期跑：缓冲都是固定大小的局部数组，结果的切片做成常量数组
fn static_program(pattern: []const u8) Static {
    #eval_quota(200000000); // \p{L} 这种大字符类要几千万步（release 版的编译器一秒两三千万步）
    var nodes: [1024]Node = undefined;
    var kids: [1024]u32 = undefined;
    var ranges: [4096]Range = undefined;
    var scratch: [256]u32 = undefined;
    var tmp: [4096]Range = undefined;
    var set: [4096]Range = undefined;
    var names: [64]GroupName = undefined;
    var prog: [8192]Inst = undefined;
    var rprog: [8192]Inst = undefined;
    var classes: [64]Class = undefined;
    var trie: [4096]TrieNode = undefined;
    var leaves: [1024]u32 = undefined;
    // 这里的 Vec 都是 fixed 的（借上面栈上的数组，不归它放），结果直接拿 items：不用 deinit
    @allow(.deinit)
    var b = Builder{
        .parser = .{
            .p = pattern,
            .nodes = Vec(Node).fixed(nodes[0..]),
            .kids = Vec(u32).fixed(kids[0..]),
            .ranges = Vec(Range).fixed(ranges[0..]),
            .scratch = Vec(u32).fixed(scratch[0..]),
            .tmp = Vec(Range).fixed(tmp[0..]),
            .set = Vec(Range).fixed(set[0..]),
            .names = Vec(GroupName).fixed(names[0..])
        },
        .prog = Vec(Inst).fixed(prog[0..]),
        .rprog = Vec(Inst).fixed(rprog[0..]),
        .classes = Vec(Class).fixed(classes[0..]),
        .trie = Vec(TrieNode).fixed(trie[0..]),
        .leaves = Vec(u32).fixed(leaves[0..]),
    };
    b.build(pattern) catch |e| {
        const at = if (e == error.too_big) 0 else #min(b.parser.at, pattern.len -| 1);
        return .{
            .prog = &.{},
            .rprog = &.{},
            .classes = &.{},
            .names = &.{},
            .groups = 0,
            .bad_at = at,
            .what = b.parser.what,
            .too_big = e == error.too_big
        };
    };
    return .{
        .prog = b.prog.items,
        .rprog = b.rprog.items,
        .classes = b.classes.items,
        .names = b.parser.names.items,
        .groups = b.parser.groups + 1,
        .bad_at = none,
        .too_big = false
    };
}

// 编好的程序 → Regex：分配 Pike VM 用的内存（两块：u32 的线程表 / 标记 / 栈，usize 的槽，再切成各部分）
fn from_program(
    a: mem.Allocator, prog: []const Inst, rprog: []const Inst, classes: []const Class, names: []const GroupName,
    ngroups: u32, owned: bool
) Regex {
    const n = prog.len;
    const groups = ngroups as usize;
    const ns = 2 * groups;
    const ints = mem.alloc(a, u32, 3 * n + 2 * n + 2);
    const slots = mem.alloc(a, usize, 2 * n * ns + ns + (2 * n + 3) * ns);
    return Regex{
        .a,
        .prog,
        .rprog,
        .classes,
        .owned,
        .groups,
        .names,
        .fwd = Dfa.init(prog, classes, true),
        .all = Dfa.init(prog, classes, false),
        .rev = Dfa.init(rprog, classes, false),
        .ints,
        .slots,
        .cur = ints[0..n],
        .nxt = ints[n .. 2 * n],
        .mark = ints[2 * n .. 3 * n],
        .stack = ints[3 * n ..],
        .slots_cur = slots[0 .. n * ns],
        .slots_nxt = slots[n * ns .. 2 * n * ns],
        .best = slots[2 * n * ns .. 2 * n * ns + ns],
        .stack_slots = slots[2 * n * ns + ns ..],
    };
}

// ---------------------------------------------------------------- 编译用的数组

//*
能长的数组：有分配器时满了翻倍（同 collections.List）；没有分配器时是固定的缓冲（编译期编译用），满了算 too_big。
编译器内部用，编译期的解释器不能经接口值调用，所以分配器只在满了要长的时候碰
*//
const Vec(T: type) = struct {
    items: []T = &.{},
    cap: usize = 0,
    a: ?mem.Allocator = null,

    fn fixed(buf: []T) Self {
        return .{ .items = buf[0..0], .cap = buf.len };
    }

    fn len(self: *const Self) usize {
        return self.items.len;
    }

    fn push(self: *Self, x: T) !void {
        const n = self.items.len;
        if (n == self.cap) (try self.grow(n + 1));
        self.items = self.items.ptr[0 .. n + 1];
        self.items[n] = x;
    }

    fn append(self: *Self, xs: []const T) !void {
        const n = self.items.len;
        if (n + xs.len > self.cap) (try self.grow(n + xs.len));
        self.items = self.items.ptr[0 .. n + xs.len];
        for x, i in xs, [0..) { self.items[n + i] = x; }
    }

    fn pop(self: *Self) ?T {
        if (self.items.len == 0) return null;
        const x = self.items[^1];
        self.items = self.items[0..^1];
        return x;
    }

    fn truncate(self: *Self, n: usize) void {
        self.items = self.items[0..n];
    }

    fn grow(self: *Self, need: usize) !void {
        const a = self.a ?? return error.too_big;
        var cap = if (self.cap < 16) 16 else self.cap * 2;
        if (cap < need) cap = need;
        const grown = mem.realloc(a, self.items.ptr[0..self.cap], cap);
        self.items = grown[0..self.items.len];
        self.cap = cap;
    }

    // 交出装着的（按长度重新分配）；之后是空的
    fn to_owned(self: *Self) ![]T {
        const a = self.a ?? return error.too_big;
        const out = mem.realloc(a, self.items.ptr[0..self.cap], self.items.len);
        self.items = &.{};
        self.cap = 0;
        return out;
    }

    fn deinit(self: *Self) void {
        if (self.a) |a| {
            if (self.cap > 0) mem.free(a, self.items.ptr[0..self.cap]);
        }
        self.items = &.{};
        self.cap = 0;
    }
};

// 解析和编两份程序要的全部数组
const Builder = struct {
    parser: Parser,
    prog: Vec(Inst),
    rprog: Vec(Inst),
    classes: Vec(Class), // 两份程序共用
    trie: Vec(TrieNode),
    leaves: Vec(u32),

    fn init(a: mem.Allocator) Builder {
        return .{
            .parser = .{
                .p = "",
                .nodes = .{ .a },
                .kids = .{ .a },
                .ranges = .{ .a },
                .scratch = .{ .a },
                .tmp = .{ .a },
                .set = .{ .a },
                .names = .{ .a }
            },
            .prog = .{ .a },
            .rprog = .{ .a },
            .classes = .{ .a },
            .trie = .{ .a },
            .leaves = .{ .a },
        };
    }

    fn deinit(self: *Builder) void {
        self.parser.deinit();
        self.prog.deinit();
        self.rprog.deinit();
        self.classes.deinit();
        self.trie.deinit();
        self.leaves.deinit();
    }

    // 解析，编正着的（save 0、树、save 1、match）和倒着的（倒着的树、match）
    fn build(self: *Builder, pattern: []const u8) !void {
        const root = try self.parser.whole(pattern);
        try self.emit_program(root, false, &self.prog);
        try self.emit_program(root, true, &self.rprog);
    }

    fn emit_program(self: *Builder, root: u32, reverse: bool, out: *Vec(Inst)) !void {
        var e = Emitter{
            .nodes = self.parser.nodes.items,
            .kids = self.parser.kids.items,
            .ranges = self.parser.ranges.items,
            .reverse,
            .prog = out,
            .classes = &self.classes,
            .trie = &self.trie,
            .leaves = &self.leaves
        };
        if (!reverse) (try e.inst(.{ .op = .save, .a = 0 }));
        try e.emit(root);
        if (!reverse) (try e.inst(.{ .op = .save, .a = 1 }));
        try e.inst(.{ .op = .match });
    }
};

// ---------------------------------------------------------------- 语法树和解析

// 写法里的标志
const Flags = struct { fold: bool = false, lines: bool = false, dot_all: bool = false }; // (?i) (?m) (?s)

const Kind = enum(u8) { empty, lit, class, concat, alt, repeat, group, bol, eol, line_start, line_end, word_b };

// lit：a 是码点；class：ranges[a .. a + b]（排好、合并过）；concat / alt：kids[a .. a + b]；
// repeat：a 是子节点，b..c 次（c 是 inf 时不限），lazy；group：a 是子节点，b 是第几组（0 是不捕获的）
const Node = struct { kind: Kind, a: u32 = 0, b: u32 = 0, c: u32 = 0, lazy: bool = false };

// 递归下降
const Parser = struct {
    p: []const u8,
    i: usize = 0,
    groups: u32 = 0,
    nodes: Vec(Node),
    kids: Vec(u32),
    ranges: Vec(Range),
    scratch: Vec(u32), // 正在解析的各层的子节点（一层解析完搬进 kids）
    tmp: Vec(Range), // 正在解析的字符类的区间
    set: Vec(Range), // \p{…} 查出来的区间（取反前）
    names: Vec(GroupName), // 命名的分组（名字指着写法）
    on: Flags = .{},
    what: []const u8 = "", // 写法错：是什么、在第几个字节（bad 记的）
    at: usize = 0,

    fn whole(self: *Parser, pattern: []const u8) !u32 {
        self.p = pattern;
        const root = try self.alt();
        if (self.i != pattern.len) return self.bad(self.i, "this ')' has no '(' before it");
        return root;
    }

    fn bad(self: *Parser, at: usize, what: []const u8) anyerror {
        self.at = at;
        self.what = what;
        return error.syntax;
    }

    fn deinit(self: *Parser) void {
        self.nodes.deinit();
        self.kids.deinit();
        self.ranges.deinit();
        self.scratch.deinit();
        self.tmp.deinit();
        self.set.deinit();
        self.names.deinit();
    }

    fn node(self: *Parser, n: Node) !u32 {
        try self.nodes.push(n);
        return (self.nodes.len() - 1) as u32;
    }

    // scratch[from..] 搬进 kids：返回在 kids 里的起点
    fn take_kids(self: *Parser, from: usize) !u32 {
        const at = self.kids.len() as u32;
        try self.kids.append(self.scratch.items[from..]);
        self.scratch.truncate(from);
        return at;
    }

    // a|b|c
    fn alt(self: *Parser) !u32 {
        const from = self.scratch.len();
        const first = try self.concat();
        try self.scratch.push(first);
        while (self.i < self.p.len and self.p[self.i] == '|') {
            self.i += 1;
            const next = try self.concat();
            try self.scratch.push(next);
        }
        const n = self.scratch.len() - from;
        if (n == 1) return self.scratch.pop().!;
        const at = try self.take_kids(from);
        return self.node(.{ .kind = .alt, .a = at, .b = n as u32 });
    }

    fn concat(self: *Parser) !u32 {
        const from = self.scratch.len();
        while (self.i < self.p.len and self.p[self.i] != '|' and self.p[self.i] != ')') {
            const x = try self.repeat();
            try self.scratch.push(x);
        }
        const n = self.scratch.len() - from;
        if (n == 0) return self.node(.{ .kind = .empty });
        if (n == 1) return self.scratch.pop().!;
        const at = try self.take_kids(from);
        return self.node(.{ .kind = .concat, .a = at, .b = n as u32 });
    }

    // 一个原子加上后面的 * + ? {m,n}
    fn repeat(self: *Parser) !u32 {
        var x = try self.atom();
        while (self.i < self.p.len) {
            const c = self.p[self.i];
            var lo: u32 = 0;
            var hi: u32 = inf;
            if (c == '*') {
                self.i += 1;
            } else if (c == '+') {
                self.i += 1;
                lo = 1;
            } else if (c == '?') {
                self.i += 1;
                hi = 1;
            } else if (c == '{' and self.counted(&lo, &hi)) {
                // 已经读完 {m,n}
            } else {
                break;
            }
            const lazy = self.i < self.p.len and self.p[self.i] == '?';
            if (lazy) self.i += 1;
            x = try self.node(.{ .kind = .repeat, .a = x, .b = lo, .c = hi, .lazy });
        }
        return x;
    }

    // {m} {m,} {m,n}；不是这个写法时按字面的 { 算（同 RE2）
    fn counted(self: *Parser, lo: *u32, hi: *u32) bool {
        var j = self.i + 1;
        var m: u32 = 0;
        var digits = false;
        while (j < self.p.len and self.p[j] >= '0' and self.p[j] <= '9' and m <= 1000) : (j += 1) {
            m = m * 10 + (self.p[j] - '0') as u32;
            digits = true;
        }
        if (!digits or j >= self.p.len) return false;
        var n = m;
        if (self.p[j] == ',') {
            j += 1;
            n = inf;
            var nd = false;
            var v: u32 = 0;
            while (j < self.p.len and self.p[j] >= '0' and self.p[j] <= '9' and v <= 1000) : (j += 1) {
                v = v * 10 + (self.p[j] - '0') as u32;
                nd = true;
            }
            if (nd) n = v;
        }
        if (j >= self.p.len or self.p[j] != '}') return false;
        if (m > 1000 or (n != inf and (n > 1000 or n < m))) return false;
        lo.* = m;
        hi.* = n;
        self.i = j + 1;
        return true;
    }

    fn atom(self: *Parser) !u32 {
        if (self.i >= self.p.len) return self.bad(self.i, "something is missing at the end");
        const c = self.p[self.i];
        if (c == '(') {
            const open = self.i;
            self.i += 1;
            var g: u32 = 0;
            const outer = self.on; // 组里的标志只管到组的结尾
            if (self.i < self.p.len and self.p[self.i] == '?') {
                self.i += 1;
                if (try self.group_name()) |name| {
                    self.groups += 1;
                    g = self.groups;
                    try self.names.push(.{ .name, .index = g });
                } else {
                    // (?:  (?i)  (?-i)  (?im-s:
                    var on = true;
                    var any = false;
                    var flags = self.on;
                    while (self.i < self.p.len) : (self.i += 1) {
                        switch (self.p[self.i]) {
                            '-' => {
                                if (!on) return self.bad(self.i, "only one '-' in the flags");
                                on = false;
                                any = false; // - 后面得有
                                continue;
                            },
                            'i' => flags.fold = on,
                            'm' => flags.lines = on,
                            's' => flags.dot_all = on,
                            else => break,
                        }
                        any = true;
                    }
                    if (self.i >= self.p.len) return self.bad(open, "this '(' is never closed");
                    if (self.p[self.i] in "=!<")
                        return self.bad(
                            open, "looking ahead or behind isn't supported (the search is always linear in time)"
                        );
                    if (!on and !any) return self.bad(self.i, "a flag goes after the '-' (i, m, s)");
                    if (self.p[self.i] == ')') { // (?i)：管到所在的组结尾
                        if (!any) return self.bad(open, "'(?)' says nothing: flags go in it, '(?i)'");
                        self.i += 1;
                        self.on = flags;
                        return self.node(.{ .kind = .empty });
                    }
                    if (self.p[self.i] != ':')
                        return self.bad(self.i, "not a flag: 'i', 'm' and 's' are the ones there are");
                    self.i += 1;
                    self.on = flags;
                }
            } else {
                self.groups += 1;
                g = self.groups;
            }
            const inner = try self.alt();
            self.on = outer;
            if (self.i >= self.p.len or self.p[self.i] != ')') return self.bad(open, "this '(' is never closed");
            self.i += 1;
            return self.node(.{ .kind = .group, .a = inner, .b = g });
        }
        if (c == ')') return self.bad(self.i, "this ')' has no '(' before it, or nothing comes between them");
        if (c == '*' or c == '+' or c == '?')
            return self.bad(
                self.i, "there's nothing in front to repeat (a plain '*', '+' or '?' is written '\\*', '\\+', '\\?')"
            );
        self.i += 1;
        if (c == '.') { // 除了 \n 的码点；(?s) 时全部
            self.tmp.truncate(0);
            if (self.on.dot_all) {
                try self.tmp.push(.{ .lo = 0, .hi = max_cp });
                return self.class_from_tmp(false);
            }
            try self.tmp.push(.{ .lo = 0, .hi = 9 });
            try self.tmp.push(.{ .lo = 11, .hi = max_cp });
            return self.class_from_tmp(false);
        }
        if (c == '^') return self.node(.{ .kind = if (self.on.lines) .line_start else .bol });
        if (c == '$') return self.node(.{ .kind = if (self.on.lines) .line_end else .eol });
        if (c == '[') return self.bracket();
        if (c == '\\') return self.escape();
        self.i -= 1;
        return self.lit(try self.next_cp());
    }

    // 字面：(?i) 时换成和它折叠成同一个的那几个
    fn lit(self: *Parser, cp: u32) !u32 {
        if (self.on.fold) {
            var buf: [8]u32 = undefined;
            const n = text.case_orbit(cp, &buf);
            if (n > 1) {
                self.tmp.truncate(0);
                for x in buf[0..n] { (try self.tmp.push(.{ .lo = x, .hi = x })); }
                return self.class_from_tmp(false);
            }
        }
        return self.node(.{ .kind = .lit, .a = cp });
    }

    // (?P<name> 或 (?<name>：给出名字；不是这两种时什么都没读、给 null（(?<= (?<! 这类环视不支持，是写法错）
    fn group_name(self: *Parser) !?[]const u8 {
        var j = self.i;
        if (j < self.p.len and self.p[j] == 'P') j += 1;
        if (j >= self.p.len or self.p[j] != '<') return null;
        j += 1;
        const start = j;
        while (j < self.p.len and is_word(self.p[j])) : (j += 1) {}
        if (j == start or j >= self.p.len or self.p[j] != '>' or (self.p[start] >= '0' and self.p[start] <= '9')) {
            if (j < self.p.len and self.p[j] in "=!")
                return self.bad(self.i, "looking behind isn't supported (the search is always linear in time)");
            return self.bad(start, "a group's name is letters, digits and '_', then '>'");
        }
        const name = self.p[start..j];
        for n in self.names.items {
            if (n.name == name) return self.bad(start, "another group has this name already");
        }
        self.i = j + 1;
        return name;
    }

    fn next_cp(self: *Parser) !u32 {
        const d = text.decode(self.p[self.i..]);
        if (!d.ok) return self.bad(self.i, "not valid UTF-8");
        self.i += d.len;
        return d.cp;
    }

    // \ 后面（\b、字符类的转义、单个字符的转义）
    fn escape(self: *Parser) !u32 {
        if (self.i >= self.p.len) return self.bad(self.i - 1, "nothing goes after this '\\' (a plain one is '\\\\')");
        if (self.p[self.i] == 'b') {
            self.i += 1;
            return self.node(.{ .kind = .word_b });
        }
        self.tmp.truncate(0);
        if (try self.class_escape()) return self.class_from_tmp(false);
        return self.lit(try self.char_escape());
    }

    // \d \w \s（只算 ASCII）、大写的反面、\p{…} \P{…}：区间加进 tmp；不是这些返回 false（什么都没读）
    fn class_escape(self: *Parser) !bool {
        const c = self.p[self.i];
        var buf: [4]Range = undefined;
        var n: usize = 0;
        if (c == 'd' or c == 'D') {
            buf[0] = .{ .lo = '0', .hi = '9' };
            n = 1;
        } else if (c == 'w' or c == 'W') {
            buf[0] = .{ .lo = '0', .hi = '9' };
            buf[1] = .{ .lo = 'A', .hi = 'Z' };
            buf[2] = .{ .lo = '_', .hi = '_' };
            buf[3] = .{ .lo = 'a', .hi = 'z' };
            n = 4;
        } else if (c == 's' or c == 'S') {
            buf[0] = .{ .lo = 9, .hi = 13 }; // \t \n \v \f \r
            buf[1] = .{ .lo = ' ', .hi = ' ' };
            n = 2;
        } else if (c == 'p' or c == 'P') {
            self.i += 1;
            try self.unicode_class(c == 'P');
            return true;
        } else {
            return false;
        }
        self.i += 1;
        if (c >= 'A' and c <= 'Z') (try push_complement(buf[0..n], &self.tmp)) else try self.tmp.append(buf[0..n]);
        return true;
    }

    // \p{名字} 或者 \p 加一个字母：一般类别（L、Lu……）、文字（Greek、Han……，不分大小写）、Any
    fn unicode_class(self: *Parser, neg: bool) !void {
        const from = self.i;
        if (self.i >= self.p.len)
            return self.bad(from - 1, "'\\p' takes a category or a script: '\\p{L}', '\\p{Greek}'");
        var name: []const u8 = self.p[self.i .. self.i + 1];
        if (self.p[self.i] == '{') {
            var j = self.i + 1;
            while (j < self.p.len and self.p[j] != '}') : (j += 1) {}
            if (j >= self.p.len) return self.bad(from, "this '{' is never closed");
            name = self.p[self.i + 1 .. j];
            self.i = j + 1;
        } else {
            self.i += 1;
        }
        self.set.truncate(0);
        const mask = category_mask(name);
        if (mask != 0) {
            var next: u32 = 0; // 表里下一个没讲到的码点（要 Cn 时空隙就是）
            var it = text.category_table();
            while (it.next()) |r| {
                if (mask & 1 != 0 and r.lo > next) (try add_merged(&self.set, next, r.lo - 1));
                if (mask & ((1 as u32) << r.value) != 0) (try add_merged(&self.set, r.lo, r.hi));
                next = r.hi + 1;
            }
            if (mask & 1 != 0 and next <= max_cp) (try add_merged(&self.set, next, max_cp));
        } else if (text.ascii.eql_ignore_case(name, "any")) {
            try self.set.push(.{ .lo = 0, .hi = max_cp });
        } else {
            const id = text.script_id(name) ?? return self.bad(from, "no Unicode category or script has this name");
            var it = text.script_table();
            while (it.next()) |r| {
                if (r.value == id) (try add_merged(&self.set, r.lo, r.hi));
            }
        }
        if (neg) (try push_complement(self.set.items, &self.tmp)) else try self.tmp.append(self.set.items);
    }

    // 单个字符的转义：\n \t \r、\xHH、\x{H…}、标点和非 ASCII 的照字面；别的字母、数字留着以后用，算写法错
    fn char_escape(self: *Parser) !u32 {
        const c = self.p[self.i];
        if (c == 'n' or c == 't' or c == 'r') {
            self.i += 1;
            return if (c == 'n') 10 else if (c == 't') 9 else 13;
        }
        if (c == 'x') {
            self.i += 1;
            return self.hex();
        }
        if (c >= '0' and c <= '9')
            return self.bad(self.i, "referring back to a group isn't supported (the search is always linear in time)");
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z'))
            return self.bad(self.i, "not an escape: there's '\\d \\w \\s \\b \\n \\t \\r \\xHH \\p{…}'");
        return self.next_cp();
    }

    fn hex(self: *Parser) !u32 {
        const from = self.i;
        const said = "two hex digits go after '\\x', or a code point in braces, '\\x{1F600}'";
        var v: u32 = 0;
        if (self.i < self.p.len and self.p[self.i] == '{') {
            self.i += 1;
            var digits: u32 = 0;
            while (self.i < self.p.len and self.p[self.i] != '}') : (self.i += 1) {
                const d = (text.ascii.hex_value(self.p[self.i]) ?? return self.bad(from, said)) as u32;
                digits += 1;
                if (digits > 6) return self.bad(from, said);
                v = v * 16 + d;
            }
            if (self.i >= self.p.len or digits == 0) return self.bad(from, said);
            self.i += 1;
        } else {
            for _ in [0..2) {
                if (self.i >= self.p.len) return self.bad(from, said);
                const d = (text.ascii.hex_value(self.p[self.i]) ?? return self.bad(from, said)) as u32;
                v = v * 16 + d;
                self.i += 1;
            }
        }
        if (v > max_cp or (v >= 0xD800 and v <= 0xDFFF)) return self.bad(from, said);
        return v;
    }

    // [abc] [^a-z] [\d_] [α-ω] [\p{Greek}]
    fn bracket(self: *Parser) !u32 {
        const open = self.i - 1;
        self.tmp.truncate(0);
        var neg = false;
        if (self.i < self.p.len and self.p[self.i] == '^') {
            neg = true;
            self.i += 1;
        }
        var first = true;
        while (true) {
            if (self.i >= self.p.len) return self.bad(open, "this '[' is never closed (a plain one is '\\[')");
            if (self.p[self.i] == ']' and !first) break;
            first = false;
            var lo: u32 = 0;
            if (self.p[self.i] == '\\') {
                self.i += 1;
                if (self.i >= self.p.len) return self.bad(open, "this '[' is never closed");
                if (try self.class_escape()) continue;
                lo = try self.char_escape();
            } else {
                lo = try self.next_cp();
            }
            var hi = lo;
            if (self.i + 1 < self.p.len and self.p[self.i] == '-' and self.p[self.i + 1] != ']') {
                self.i += 1;
                if (self.p[self.i] == '\\') {
                    self.i += 1;
                    if (self.i >= self.p.len) return self.bad(open, "this '[' is never closed");
                    hi = try self.char_escape();
                } else {
                    hi = try self.next_cp();
                }
                if (hi < lo) return self.bad(self.i - 1, "this range runs backwards: the smaller one goes first");
            }
            try self.tmp.push(.{ .lo, .hi });
        }
        self.i += 1; // ]
        return self.class_from_tmp(neg);
    }

    // tmp 的区间排好、相邻的合并，tmp 只留合并后的；给出段数
    fn merge_tmp(self: *Parser) usize {
        sort_ranges(self.tmp.items);
        var n: usize = 0;
        for r in self.tmp.items {
            if (n > 0 and r.lo <= self.tmp.items[n - 1].hi +| 1) {
                if (r.hi > self.tmp.items[n - 1].hi) self.tmp.items[n - 1].hi = r.hi;
            } else {
                self.tmp.items[n] = r;
                n += 1;
            }
        }
        self.tmp.truncate(n);
        return n;
    }

    // tmp 里的区间排好、合并（(?i) 时加上折叠成同一个的，neg 时再取反）放进 ranges，出一个 class 节点
    fn class_from_tmp(self: *Parser, neg: bool) !u32 {
        var n = self.merge_tmp();
        if (self.on.fold) {
            // 两遍：[K] 第一遍加进 k，第二遍才加得进同样折成 k 的开尔文符号
            for _ in [0..2) {
                var it = text.fold_pairs();
                while (it.next()) |pr| {
                    const from_in = in_ranges(self.tmp.items[0..n], pr[0]);
                    const to_in = in_ranges(self.tmp.items[0..n], pr[1]);
                    if (from_in != to_in) {
                        const x = if (from_in) pr[1] else pr[0];
                        try self.tmp.push(.{ .lo = x, .hi = x });
                    }
                }
                n = self.merge_tmp();
            }
        }
        const at = self.ranges.len() as u32;
        if (neg) (try push_complement(self.tmp.items[0..n], &self.ranges))
        else try self.ranges.append(self.tmp.items[0..n]);
        return self.node(.{ .kind = .class, .a = at, .b = self.ranges.len() as u32 - at });
    }
};

// 排好的区间里有没有 cp
fn in_ranges(rs: []const Range, cp: u32) bool {
    var lo: usize = 0;
    var hi = rs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < rs[mid].lo) hi = mid else if (cp > rs[mid].hi) lo = mid + 1 else return true;
    }
    return false;
}

// 命名的分组：名字和第几组
const GroupName = struct { name: []const u8, index: u32 };

// 按 lo 排（插入排序：不分配、编译期也能跑；字符类的区间大多已经排好）
fn sort_ranges(rs: []Range) void {
    var i: usize = 1;
    while (i < rs.len) : (i += 1) {
        const x = rs[i];
        var j = i;
        while (j > 0 and rs[j - 1].lo > x.lo) : (j -= 1) rs[j] = rs[j - 1];
        rs[j] = x;
    }
}

// 加一段（按顺序来的）：和前一段挨着就并上
fn add_merged(out: *Vec(Range), lo: u32, hi: u32) !void {
    const n = out.len();
    if (n > 0 and out.items[n - 1].hi + 1 == lo) {
        out.items[n - 1].hi = hi;
        return;
    }
    try out.push(.{ .lo, .hi });
}

// set（排好、不重叠）在 [0, max_cp] 里的补集，加到 out 后面
fn push_complement(set: []const Range, out: *Vec(Range)) !void {
    var next: u32 = 0;
    for r in set {
        if (r.lo > next) (try out.push(.{ .lo = next, .hi = r.lo - 1 }));
        next = r.hi + 1;
    }
    if (next <= max_cp) (try out.push(.{ .lo = next, .hi = max_cp }));
}

// 一般类别的名字 → text.category_ranges 要的位：两个字母的是一类；一个字母的是这一大类全部（C 不含没分配的 Cn，同 RE2 / Go）
fn category_mask(name: []const u8) u32 {
    const names = "CnLuLlLtLmLoMnMcMeNdNlNoPcPdPsPePiPfPoSmScSkSoZsZlZpCcCfCsCo";
    var m: u32 = 0;
    var k: u32 = 0;
    while (k < 30) : (k += 1) {
        const x = names[(2 * k) as usize];
        const y = names[(2 * k + 1) as usize];
        if (name.len == 1 and k > 0 and x == name[0]) m |= (1 as u32) << k;
        if (name.len == 2 and x == name[0] and y == name[1]) m |= (1 as u32) << k;
    }
    return m;
}

// ---------------------------------------------------------------- 语法树 → 指令（Thompson 构造）

// 字符类的 UTF-8 前缀树：一个节点是一个字节区间，孩子是下一个字节
const TrieNode = struct { lo: u8 = 0, hi: u8 = 0, first: u32 = nil, last: u32 = nil, next: u32 = nil };

const Emitter = struct {
    nodes: []const Node,
    kids: []const u32,
    ranges: []const Range,
    reverse: bool, // 倒着的程序：连接倒过来、^ $ 对调、字节序列倒过来、不要 save
    prog: *Vec(Inst),
    classes: *Vec(Class), // 两个程序共用
    trie: *Vec(TrieNode),
    leaves: *Vec(u32), // 这个字符类里编过的叶子：一对一对的（lo << 8 | hi、指令的位置）

    fn here(self: *Emitter) u32 {
        return self.prog.len() as u32;
    }

    fn inst(self: *Emitter, in: Inst) !void {
        if (self.prog.len() >= max_inst) return error.too_big;
        try self.prog.push(in);
    }

    // 一串 jmp 用 a 串成的链（nil 结尾）：都改成跳到 target
    fn patch(self: *Emitter, chain: u32, target: u32) void {
        var k = chain;
        while (k != nil) {
            const next = self.prog.items[k as usize].a;
            self.prog.items[k as usize].a = target;
            k = next;
        }
    }

    fn set_split(self: *Emitter, at: u32, body: u32, out: u32, lazy: bool) void {
        self.prog.items[at as usize].a = if (lazy) out else body;
        self.prog.items[at as usize].b = if (lazy) body else out;
    }

    fn emit(self: *Emitter, idx: u32) !void {
        const n = self.nodes[idx as usize];
        switch (n.kind) {
            .empty => {},
            .lit => {
                var buf: [4]u8 = undefined;
                const len = text.encode(n.a, &buf);
                for j in [0..len) {
                    const k = if (self.reverse) len - 1 - j else j;
                    try self.inst(.{ .op = .byte, .a = buf[k] as u32 });
                }
            },
            .class => try self.class(self.ranges[n.a as usize .. (n.a + n.b) as usize]),
            .concat => {
                for j in [0 .. n.b as usize) {
                    const k = if (self.reverse) n.b as usize - 1 - j else j;
                    try self.emit(self.kids[n.a as usize + k]);
                }
            },
            .alt => { // split L1, L2; L1: 第一个; jmp END; L2: split …；最后一个不要 split
                var chain: u32 = nil;
                for j in [0 .. n.b as usize) {
                    const last = j + 1 == n.b as usize;
                    const s = self.here();
                    if (!last) (try self.inst(.{ .op = .split, .a = s + 1 }));
                    try self.emit(self.kids[n.a as usize + j]);
                    if (!last) {
                        const jp = self.here();
                        try self.inst(.{ .op = .jmp, .a = chain });
                        chain = jp;
                        self.prog.items[s as usize].b = self.here();
                    }
                }
                self.patch(chain, self.here());
            },
            .repeat => try self.repeat(n),
            .group => {
                if (n.b > 0 and !self.reverse) (try self.inst(.{ .op = .save, .a = 2 * n.b }));
                try self.emit(n.a);
                if (n.b > 0 and !self.reverse) (try self.inst(.{ .op = .save, .a = 2 * n.b + 1 }));
            },
            .bol => try self.inst(.{ .op = if (self.reverse) Op.eol else Op.bol }),
            .eol => try self.inst(.{ .op = if (self.reverse) Op.bol else Op.eol }),
            .line_start => try self.inst(.{ .op = if (self.reverse) Op.line_end else Op.line_start }),
            .line_end => try self.inst(.{ .op = if (self.reverse) Op.line_start else Op.line_end }),
            .word_b => try self.inst(.{ .op = .word_b }),
        }
    }

    // 先铺 lo 份，再是可选的：不限时是循环，限了是一串嵌套的可选（跳过一份就跳过剩下的全部）
    fn repeat(self: *Emitter, n: Node) !void {
        var k: u32 = 0;
        while (k < n.b) : (k += 1) (try self.emit(n.a));
        if (n.c == inf) { // L: split body, END; body; jmp L
            const l = self.here();
            try self.inst(.{ .op = .split });
            try self.emit(n.a);
            try self.inst(.{ .op = .jmp, .a = l });
            self.set_split(l, l + 1, self.here(), n.lazy);
            return;
        }
        var chain: u32 = nil; // 可选份的 split 用 b 串起来，最后一起填
        while (k < n.c) : (k += 1) {
            const l = self.here();
            try self.inst(.{ .op = .split, .b = chain });
            chain = l;
            try self.emit(n.a);
        }
        const end = self.here();
        while (chain != nil) {
            const next = self.prog.items[chain as usize].b;
            self.set_split(chain, chain + 1, end, n.lazy);
            chain = next;
        }
    }

    // 字符类：ASCII 的部分一条指令（位图 / 区间 / 字节）；多字节的按 UTF-8 拆成字节区间的序列，插进前缀树，编成 split 链
    fn class(self: *Emitter, rs: []const Range) !void {
        var ascii = Class{};
        var nascii: u32 = 0;
        var lo1: u32 = 0;
        var hi1: u32 = 0;
        self.trie.truncate(0);
        self.leaves.truncate(0);
        try self.trie.push(.{}); // 根
        for r in rs {
            if (r.lo < 0x80) {
                const h = if (r.hi < 0x80) r.hi else 0x7F;
                ascii.range(r.lo as u8, h as u8);
                nascii += 1;
                lo1 = r.lo;
                hi1 = h;
            }
            if (r.hi >= 0x80) (try self.utf8_ranges(if (r.lo < 0x80) 0x80 else r.lo, r.hi));
        }
        var ains: ?Inst = null;
        if (nascii == 1 and lo1 == hi1) {
            ains = Inst{ .op = .byte, .a = lo1 };
        } else if (nascii == 1) {
            ains = Inst{ .op = .range, .a = lo1, .b = hi1 };
        } else if (nascii > 1) {
            try self.classes.push(ascii);
            ains = Inst{ .op = .class, .a = (self.classes.len() - 1) as u32 };
        }
        const first = self.trie.items[0].first;
        if (first == nil) { // 只有 ASCII 的（或者空的：什么都不匹配）
            try self.inst(ains ?? Inst{ .op = .range, .a = 1, .b = 0 });
            return;
        }
        var chain: u32 = nil;
        if (ains) |x| {
            const s = self.here();
            try self.inst(.{ .op = .split, .a = s + 1 });
            try self.inst(x);
            const jp = self.here();
            try self.inst(.{ .op = .jmp, .a = chain });
            chain = jp;
            self.prog.items[s as usize].b = self.here();
        }
        try self.alts(first, &chain);
        self.patch(chain, self.here());
    }

    // trie 里从 k 开始的一串兄弟编成 split 链；叶子编成 range + jmp END（同一个区间的叶子只编一次，后面的直接跳过去）
    fn alts(self: *Emitter, k0: u32, chain: *u32) !void {
        var k = k0;
        while (k != nil) {
            const t = self.trie.items[k as usize];
            const last = t.next == nil;
            const s = self.here();
            if (!last) (try self.inst(.{ .op = .split, .a = s + 1 }));
            if (t.first == nil) {
                const key = (t.lo as u32) << 8 | t.hi as u32;
                var shared: u32 = nil;
                var j: usize = 0;
                while (j + 1 < self.leaves.len()) : (j += 2) {
                    if (self.leaves.items[j] == key) shared = self.leaves.items[j + 1];
                }
                if (shared != nil and !last) {
                    self.prog.items[s as usize].a = shared;
                } else if (shared != nil) {
                    try self.inst(.{ .op = .jmp, .a = shared });
                } else {
                    try self.leaves.push(key);
                    try self.leaves.push(self.here());
                    try self.byte_range(t.lo, t.hi);
                    const jp = self.here();
                    try self.inst(.{ .op = .jmp, .a = chain.* });
                    chain.* = jp;
                }
            } else {
                try self.byte_range(t.lo, t.hi);
                try self.alts(t.first, chain);
            }
            if (!last) self.prog.items[s as usize].b = self.here();
            k = t.next;
        }
    }

    fn byte_range(self: *Emitter, lo: u8, hi: u8) !void {
        if (lo == hi) return self.inst(.{ .op = .byte, .a = lo as u32 });
        return self.inst(.{ .op = .range, .a = lo as u32, .b = hi as u32 });
    }

    // [lo, hi]（都 ≥ 0x80）按 UTF-8 拆成序列：每个序列的各个字节各是一个区间、序列是它们的乘积（Russ Cox 的 utf8 ranges）
    fn utf8_ranges(self: *Emitter, lo0: u32, hi0: u32) !void {
        var stack: [32]Range = undefined;
        stack[0] = .{ .lo = lo0, .hi = hi0 };
        var sp: usize = 1;
        while (sp > 0) {
            sp -= 1;
            const lo = stack[sp].lo;
            const hi = stack[sp].hi;
            if (lo <= 0xDFFF and hi >= 0xD800) { // 代理区编不出来：拆开、跳过（低的那段先出来）
                if (hi > 0xDFFF) {
                    stack[sp] = .{ .lo = 0xE000, .hi };
                    sp += 1;
                }
                if (lo < 0xD800) {
                    stack[sp] = .{ .lo, .hi = 0xD7FF };
                    sp += 1;
                }
                continue;
            }
            if (lo <= 0x7FF and hi > 0x7FF) { // 按编码的长度切开
                stack[sp] = .{ .lo = 0x800, .hi };
                stack[sp + 1] = .{ .lo, .hi = 0x7FF };
                sp += 2;
                continue;
            }
            if (lo <= 0xFFFF and hi > 0xFFFF) {
                stack[sp] = .{ .lo = 0x10000, .hi };
                stack[sp + 1] = .{ .lo, .hi = 0xFFFF };
                sp += 2;
                continue;
            }
            var lb: [4]u8 = undefined;
            var hb: [4]u8 = undefined;
            const n = text.encode(lo, &lb);
            _ = text.encode(hi, &hb);
            // 后面几个字节要么都是满的 80..BF、要么前面的字节都一样：不是的话从那个边界切开
            var split = false;
            var i: u32 = 1;
            while (i < n as u32) : (i += 1) {
                const m: u32 = ((1 as u32) << (6 * i)) - 1;
                if (lo & ~m == hi & ~m) continue;
                if (lo & m != 0) {
                    stack[sp] = .{ .lo = (lo | m) + 1, .hi };
                    stack[sp + 1] = .{ .lo, .hi = lo | m };
                    sp += 2;
                    split = true;
                    break;
                }
                if (hi & m != m) {
                    stack[sp] = .{ .lo = hi & ~m, .hi };
                    stack[sp + 1] = .{ .lo, .hi = (hi & ~m) - 1 };
                    sp += 2;
                    split = true;
                    break;
                }
            }
            if (split) continue;
            var at: u32 = 0; // 根
            for j in [0..n) {
                const k = if (self.reverse) n - 1 - j else j;
                at = try self.child(at, lb[k], hb[k]);
            }
        }
    }

    // at 的孩子里 [lo, hi] 那个，没有就加在最后。正着的序列是按码点从小到大来的，共用前缀的只会是最后一个孩子：先看它（O(1)）；
    // 倒着的不按顺序，再从头找
    fn child(self: *Emitter, at: u32, lo: u8, hi: u8) !u32 {
        const last = self.trie.items[at as usize].last;
        if (last != nil and self.trie.items[last as usize].lo == lo and self.trie.items[last as usize].hi == hi)
            return last;
        if (self.reverse) {
            var k = self.trie.items[at as usize].first;
            while (k != nil) : (k = self.trie.items[k as usize].next) {
                if (self.trie.items[k as usize].lo == lo and self.trie.items[k as usize].hi == hi) return k;
            }
        }
        const idx = self.trie.len() as u32;
        try self.trie.push(.{ .lo, .hi });
        if (last == nil) self.trie.items[at as usize].first = idx else self.trie.items[last as usize].next = idx;
        self.trie.items[at as usize].last = idx;
        return idx;
    }
};

// ---------------------------------------------------------------- 懒 DFA

// 状态的标记
const searching: u8 = 1; // 没锚定、还没碰到 match：每个位置都开一个新线程（优先级最低）
const prev_word: u8 = 2; // 前一个字节是单词字符（\b 用）
const at_start: u8 = 4; // 在开头（^ 用；倒着跑时是正着的结尾）
const after_break: u8 = 16; // 前一个字节是换行（(?m) 的 ^ 用；倒着跑时是 $）。程序里没用到就不记，免得多出一倍状态
const matched: u8 = 8; // 吃进这个状态的那个字节之前，有匹配结束
const eof: u32 = 256; // 走 ε 时“下一个字节”是结尾
const unknown: u32 = 0xFFFFFFFF; // 转移还没算
const budget: usize = 2 * 1024 * 1024; // 缓存超过这么多字节就清掉

// 状态：还活着、还没走 ε 的指令（按优先级排），走 ε 等知道下一个字节再做（\b、$ 要看它）
const State = struct { start: u32, len: u32, flags: u8, eof: u8 = 0 }; // eof：0 没算过，1 结尾没匹配，2 有

const Dfa = struct {
    prog: []const Inst,
    classes: []const Class,
    by_line: bool = false, // 有 line_start、line_end
    leftmost_first: bool, // 碰到 match 丢掉优先级更低的线程（找最左、优先级最高的结尾）；不然全留着（整串匹配、倒着找最远的开头）
    byte_class: [256]u8, // 字节 → 等价类（同一类的字节在每条指令上表现一样）
    nclass: u32,
    states: collections.RawList(State) = .{},
    pcs: collections.RawList(u32) = .{}, // 各状态的指令接在一起
    trans: collections.RawList(u32) = .{}, // 状态 × 等价类 → 状态（unknown 是还没算）
    table: []u32 = &.{}, // 开放寻址：状态的下标 + 1（0 是空）
    mark: []u32 = &.{}, // 走 ε 时去重：指令上次在第几轮见过
    round: u32 = 0,
    work: collections.RawList(u32) = .{}, // 走 ε 的栈
    cons: collections.RawList(u32) = .{}, // 走完 ε 以后要吃字节的指令（按优先级）
    nxt: collections.RawList(u32) = .{},
    saved: collections.RawList(u32) = .{},
    clears: u32 = 0, // 这一次匹配里清了几次缓存

    fn init(prog: []const Inst, classes: []const Class, leftmost_first: bool) Dfa {
        var cut: [257]bool = #zero([257]bool);
        var by_line = false;
        for ins in prog {
            if (ins.op == .byte) {
                cut[ins.a as usize] = true;
                cut[ins.a as usize + 1] = true;
            } else if (ins.op == .range and ins.a <= ins.b) {
                cut[ins.a as usize] = true;
                cut[ins.b as usize + 1] = true;
            } else if (ins.op == .class) {
                for b in [1..256) { if (classes[ins.a as usize].has(b as u8) != classes[ins.a as usize].has((b - 1) as u8)) {
                    cut[b] = true;
                }; }
            } else if (ins.op == .line_start or ins.op == .line_end) {
                by_line = true;
                cut['\n'] = true;
                cut['\n' + 1] = true;
            } else if (ins.op == .word_b) {
                for b in [1..256) { if (is_word(b as u8) != is_word((b - 1) as u8)) {
                    cut[b] = true;
                }; }
            }
        }
        var bc: [256]u8 = undefined;
        var k: u32 = 0;
        for b in [0..256) {
            if (b > 0 and cut[b]) k += 1;
            bc[b] = k as u8;
        }
        return .{ .prog, .classes, .by_line, .leftmost_first, .byte_class = bc, .nclass = k + 1 };
    }

    fn deinit(self: *Dfa, a: mem.Allocator) void {
        self.states.deinit(a);
        self.pcs.deinit(a);
        self.trans.deinit(a);
        self.work.deinit(a);
        self.cons.deinit(a);
        self.nxt.deinit(a);
        self.saved.deinit(a);
        if (self.table.len > 0) mem.free(a, self.table);
        if (self.mark.len > 0) mem.free(a, self.mark);
    }

    // 从 from 往后跑，返回匹配的结尾（leftmost_first 时是最左、优先级最高的那个；不然是最后一个），没有是 none。
    // anchored 时只从 from 开始；first 时碰到第一个匹配就返回（只问有没有）
    fn forward(self: *Dfa, a: mem.Allocator, s: []const u8, from: usize, anchored: bool, first: bool) !usize {
        self.prepare(a);
        var flags: u8 = if (anchored) 0 else searching;
        if (from == 0) flags |= at_start;
        if (from > 0) flags |= self.before(s[from - 1]);
        var start: [1]u32 = .{0};
        var si = self.intern(a, if (anchored) start[0..1] else start[0..0], flags);
        var last: usize = none;
        var p = from;
        while (p < s.len) : (p += 1) {
            si = try self.go(a, si, s[p]);
            const st = self.states.items[si as usize];
            if (st.flags & matched != 0) {
                last = p;
                if (first) return last;
            }
            if (st.len == 0 and st.flags & searching == 0) return last; // 死了：后面不会再有
        }
        if (self.eof_match(a, si)) last = s.len;
        return last;
    }

    // 倒着的程序从 end 往回跑到 lo，返回最小的开头（[开头, end) 匹配），没有是 none
    fn backward(self: *Dfa, a: mem.Allocator, s: []const u8, end: usize, lo: usize) !usize {
        self.prepare(a);
        var flags: u8 = 0;
        if (end == s.len) flags |= at_start; // 倒着的“开头”是正着的结尾（倒着的程序里 $ 编成了 bol）
        if (end < s.len) flags |= self.before(s[end]);
        var start: [1]u32 = .{0};
        var si = self.intern(a, start[0..1], flags);
        var best: usize = none;
        var q = end;
        while (q > lo) {
            si = try self.go(a, si, s[q - 1]);
            const st = self.states.items[si as usize];
            if (st.flags & matched != 0) best = q;
            q -= 1;
            if (st.len == 0) return best;
        }
        // 到了 lo：lo 这里结不结束要看 lo 前面那个字节（倒着跑的“下一个”）；lo 是 0 时就是结尾
        if (lo == 0) {
            if (self.eof_match(a, si)) best = 0;
        } else {
            const t = try self.go(a, si, s[lo - 1]);
            if (self.states.items[t as usize].flags & matched != 0) best = lo;
        }
        return best;
    }

    // 刚过去的字节是 c：后面的断言要知道的
    fn before(self: *const Dfa, c: u8) u8 {
        if (is_word(c)) return prev_word;
        return if (self.by_line and c == '\n') after_break else 0;
    }

    fn prepare(self: *Dfa, a: mem.Allocator) void {
        self.clears = 0;
        if (self.mark.len == 0) {
            self.mark = mem.alloc(a, u32, self.prog.len);
            for *m in self.mark { m.* = 0; }
        }
    }

    // 状态 si 吃字节 c 到哪个状态（缓存着；缓存满了先清掉，只留 si）
    fn go(self: *Dfa, a: mem.Allocator, si_in: u32, c: u8) !u32 {
        var si = si_in;
        const idx = (si * self.nclass + self.byte_class[c] as u32) as usize;
        const t = self.trans.items[idx];
        if (t != unknown) return t;
        if (self.bytes() > budget) si = try self.reset(a, si);
        const next = self.step(a, si, c as u32);
        self.trans.items[(si * self.nclass + self.byte_class[c] as u32) as usize] = next;
        return next;
    }

    fn eof_match(self: *Dfa, a: mem.Allocator, si: u32) bool {
        if (self.states.items[si as usize].eof == 0) {
            const m = self.closure(a, si, eof);
            self.states.items[si as usize].eof = if (m) 2 else 1;
        }
        return self.states.items[si as usize].eof == 2;
    }

    // 吃 c：先按上下文走完 ε（碰到 match 记下），再让要吃字节的指令吃 c
    fn step(self: *Dfa, a: mem.Allocator, si: u32, c: u32) u32 {
        const flags = self.states.items[si as usize].flags;
        const m = self.closure(a, si, c);
        self.nxt.clear();
        for pc in self.cons.items {
            if (accepts(self.prog[pc as usize], self.classes, c as u8)) (self.nxt.push(a, pc + 1));
        }
        var nf: u8 = 0;
        if (flags & searching != 0 and !(m and self.leftmost_first)) nf |= searching;
        nf |= self.before(c as u8);
        if (m) nf |= matched;
        return self.intern(a, self.nxt.items, nf);
    }

    // 从 si 的指令（按优先级；searching 时最后加上新开的线程）走 ε：要吃字节的按顺序收进 cons，碰到 match 返回 true。
    // leftmost_first 时碰到 match 就停（优先级更低的都丢掉）
    fn closure(self: *Dfa, a: mem.Allocator, si: u32, c: u32) bool {
        const st = self.states.items[si as usize];
        self.round +%= 1;
        if (self.round == 0) { // 转了一圈：清掉标记重来
            for *x in self.mark { x.* = 0; }
            self.round = 1;
        }
        self.cons.clear();
        var found = false;
        const total = st.len + (if (st.flags & searching != 0) 1 else 0);
        var k: u32 = 0;
        while (k < total) : (k += 1) {
            const pc0 = if (k < st.len) self.pcs.items[(st.start + k) as usize] else 0;
            self.work.clear();
            self.work.push(a, pc0);
            while (self.work.pop()) |pc| {
                if (self.mark[pc as usize] == self.round) continue;
                self.mark[pc as usize] = self.round;
                const ins = self.prog[pc as usize];
                switch (ins.op) {
                    .jmp => self.work.push(a, ins.a),
                    .split => {
                        self.work.push(a, ins.b);
                        self.work.push(a, ins.a);
                    },
                    .save => self.work.push(a, pc + 1),
                    .bol => {
                        if (st.flags & at_start != 0) (self.work.push(a, pc + 1));
                    },
                    .eol => {
                        if (c == eof) (self.work.push(a, pc + 1));
                    },
                    .line_start => {
                        if (st.flags & (at_start | after_break) != 0) self.work.push(a, pc + 1);
                    },
                    .line_end => {
                        if (c == eof or c == '\n') self.work.push(a, pc + 1);
                    },
                    .word_b => {
                        const before = st.flags & prev_word != 0;
                        const after = c != eof and is_word(c as u8);
                        if (before != after) (self.work.push(a, pc + 1));
                    },
                    .match => {
                        found = true;
                        if (self.leftmost_first) return true;
                    },
                    else => self.cons.push(a, pc),
                }
            }
        }
        return found;
    }

    // 找一样的状态（标记、指令列表都一样），没有就加一个
    fn intern(self: *Dfa, a: mem.Allocator, list: []const u32, flags: u8) u32 {
        if ((self.states.len() + 1) * 2 > self.table.len) (self.grow(a));
        var h: u64 = 0xcbf29ce484222325 ^ (flags as u64);
        for x in list { h = (h ^ (x as u64)) *% 0x100000001b3; }
        const mask = self.table.len - 1;
        var i = #trunc(usize, h) & mask;
        while (self.table[i] != 0) : (i = (i + 1) & mask) {
            const si = self.table[i] - 1;
            if (self.same(si, list, flags)) return si;
        }
        const si = self.states.len() as u32;
        self.states.push(a, .{ .start = self.pcs.len() as u32, .len = list.len as u32, .flags });
        self.pcs.append_slice(a, list);
        self.trans.ensure_capacity(a, self.trans.len() + self.nclass as usize);
        for _ in [0 .. self.nclass as usize) { (self.trans.push(a, unknown)); }
        self.table[i] = si + 1;
        return si;
    }

    fn same(self: *Dfa, si: u32, list: []const u32, flags: u8) bool {
        const st = self.states.items[si as usize];
        if (st.flags != flags or st.len != list.len as u32) return false;
        for x, j in list, [0..) { if (self.pcs.items[st.start as usize + j] != x) return false; }
        return true;
    }

    fn grow(self: *Dfa, a: mem.Allocator) void {
        const n = if (self.table.len == 0) 64 else self.table.len * 2;
        const t = mem.alloc(a, u32, n);
        for *x in t { x.* = 0; }
        if (self.table.len > 0) mem.free(a, self.table);
        self.table = t;
        for st, si in self.states.items, [0..) { // 重新插一遍
            var h: u64 = 0xcbf29ce484222325 ^ (st.flags as u64);
            for x in self.pcs.items[st.start as usize .. (st.start + st.len) as usize] {
                h = (h ^ (x as u64)) *% 0x100000001b3;
            }
            var i = #trunc(usize, h) & (n - 1);
            while (t[i] != 0) i = (i + 1) & (n - 1);
            t[i] = si as u32 + 1;
        }
    }

    fn bytes(self: *Dfa) usize {
        return self.states.len() * #size_of(State) + (self.pcs.len() + self.trans.len() + self.table.len) * 4;
    }

    // 缓存满了：全清掉，只把 keep 这个状态再放回去（返回它新的下标）；一次匹配里清太多次就放弃，改用 Pike VM
    fn reset(self: *Dfa, a: mem.Allocator, keep: u32) !u32 {
        self.clears += 1;
        if (self.clears > 8) return error.gave_up;
        const st = self.states.items[keep as usize];
        self.saved.clear();
        self.saved.append_slice(a, self.pcs.items[st.start as usize .. (st.start + st.len) as usize]);
        self.states.clear();
        self.pcs.clear();
        self.trans.clear();
        for *x in self.table { x.* = 0; }
        return self.intern(a, self.saved.items, st.flags);
    }
};

import std.core.testing;

test "写法错说得出哪里、是什么；一段字照原样找" {
    const cases = [_].{ []const u8, usize, []const u8 }{
        .{ "ab(c", 2, "never closed" }, .{ "a)", 1, "no '('" }, .{ "*a", 0, "nothing in front to repeat" },
        .{ "a|+", 2, "nothing in front" }, .{ "[a-", 0, "never closed" }, .{ "[z-a]", 3, "backwards" },
        .{ "a\\", 1, "nothing goes after" }, .{ "a\\q", 2, "not an escape" }, .{ "(a)\\1", 4, "referring back" },
        .{ "(?=a)", 0, "looking ahead" },
        .{ "(?<=a)b", 2, "looking behind" },
        .{ "\\p{Nope}", 2, "no Unicode category" },
        .{ "\\xZZ", 2, "two hex digits" }, .{ "(?z)a", 2, "flag" }, .{ "(?<n>a)(?<n>b)", 10, "this name already" }
    };
    for c in cases {
        const w = problem(c.0) ?? return error.should_fail;
        try #expect(w.at == c.1);
        try #expect(w.what.contains(c.2));
    }
    try #expect(problem("a(b|c)*[^x-z]{2,3}?") == null);
    const a = testing.allocator();
    const plain = escape(a, "a.b(c)*[1]\\");
    defer mem.free(a, plain);
    var re = try compile(a, plain);
    defer re.deinit();
    try #expect(re.matches("a.b(c)*[1]\\") and !re.is_match("axb(c)*[1]\\"));
}
