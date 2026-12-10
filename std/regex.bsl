//! 正则（std.md 第 5 节，自己写，参考 RE2 / Rust 的 regex）：编成 NFA 的指令，用 Pike VM 跑——线性时间，不做反向引用和环视。
//!
//!     var re = try regex.compile(a, "([a-z]+)@([a-z]+)\\.com");
//!     defer re.deinit(a);
//!     if (re.find(text)) |m| io.println($"{m.group(text, 1)}");
//!
//! 写法：字面、.（除了 \n 的任何字节）、[abc] [^a-z]、\d \w \s \D \W \S（也能写在 [] 里）、\. 这样的转义、
//! * + ? {m} {m,} {m,n}（贪婪；后面跟 ? 是懒的）、|、( )（捕获）、(?: )、^ $、\b。匹配按字节，取最左、优先级最高的（同 Perl）。
//! 边界：写法错返回 error.syntax；{m,n} 的 n 最多 1000；Regex 里放着跑的时候用的内存，同一个 Regex 不要几个线程同时用。
//! 还没做：编译期编成状态表（comptime）、Unicode 的字符类、懒 DFA 的快速路径。

import std.mem;
import std.collections;

pub const Error = error{ syntax, too_big, out_of_memory };

const Op = enum(u8) { byte, class, any, split, jmp, save, match, bol, eol, word_b };

// 一条指令：byte 的 a 是字节；class 的 a 是类的下标；split 的 a、b 是两个去处（a 优先）；jmp 的 a；save 的 a 是槽
const Inst = struct { op: Op, a: u32 = 0, b: u32 = 0 };

// 字符类：256 位的位图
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
    fn invert(self: *Class) void {
        for (&self.bits) |*w| w.* = ~w.*;
    }
};

/// 一次匹配：整个的 [start, end)，group(s, i) 拿第 i 组（0 是整个；没参与匹配的组是 null）。
/// slots 指着 Regex 里的内存：同一个 Regex 下一次 find 以前有效
pub const Match = struct {
    start: usize,
    end: usize,
    slots: []const usize, // 每组两个：开始、结束（没有是 none）

    pub fn group(self: Match, s: []const u8, i: usize) ?[]const u8 {
        if (2 * i + 1 >= self.slots.len) return null;
        const a = self.slots[2 * i];
        const b = self.slots[2 * i + 1];
        if (a == none or b == none) return null;
        return s[a..b];
    }
};

const none: usize = 0xFFFFFFFFFFFFFFFF;

pub const Regex = struct {
    prog: []Inst,
    classes: []Class,
    groups: usize, // 含第 0 组
    ints: []u32, // 下面这些切片的两块底子
    slots: []usize,
    // Pike VM 的线程表（两份轮流用）和每个线程的槽
    cur: []u32,
    nxt: []u32,
    mark: []u32, // 指令最后一次加进哪一步的表（去重）
    slots_cur: []usize,
    slots_nxt: []usize,
    best: []usize,
    stack: []u32,
    stack_slots: []usize,

    pub fn deinit(self: *Regex, a: mem.Allocator) void {
        mem.free(a, self.prog);
        mem.free(a, self.classes);
        mem.free(a, self.ints);
        mem.free(a, self.slots);
    }

    /// 整个 s 都匹配吗（只认从开头到结尾的匹配：`a|ab` 对 "ab" 是 true）
    pub fn matches(self: *Regex, s: []const u8) bool {
        return self.run(s, 0, true) != null;
    }

    /// 从 from 起找第一个匹配
    pub fn find_at(self: *Regex, s: []const u8, from: usize) ?Match {
        return self.run(s, from, false);
    }

    pub fn find(self: *Regex, s: []const u8) ?Match {
        return self.run(s, 0, false);
    }

    // Pike VM：按位置一步一步往前，每步的线程表按优先级排；遇到 match 记下、比它优先级低的不再跑。
    // full 时只从 from 开始、只认在结尾的 match
    fn run(self: *Regex, s: []const u8, from: usize, full: bool) ?Match {
        const anchored = full;
        const ns = 2 * self.groups;
        var ncur: usize = 0;
        var found = false;
        for (self.mark) |*m| m.* = 0xFFFFFFFF;
        var pos = from;
        var step: u32 = 0;
        while (true) : (step += 1) {
            if (!found and (!anchored or pos == from)) { // 这个位置开始一个新线程（优先级最低）
                const base = self.stack_slots[0..ns];
                for (base) |*x| x.* = none;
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
                var ok = false;
                if (ins.op == .match) {
                    if (!full or pos == s.len) {
                        copy_slots(self.best[0..ns], ts);
                        found = true;
                        break; // 优先级更低的线程丢掉
                    }
                    continue;
                }
                switch (ins.op) {
                    .byte => ok = pos < s.len and c == ins.a as u8,
                    .class => ok = pos < s.len and self.classes[ins.a as usize].has(c),
                    .any => ok = pos < s.len and c != '\n',
                    else => {},
                }
                if (ok) nnext = self.add(self.nxt, self.slots_nxt, nnext, pc + 1, ts, s, pos + 1, step + 1);
            }
            if (pos >= s.len) {
                ncur = 0;
                break;
            }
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
        return Match{ .start = self.best[0], .end = self.best[1], .slots = self.best[0..ns] };
    }

    // 把从 pc 开始的线程加进表（顺着 jmp / split / save / 断言走到消耗字节或 match 的指令，用显式的栈）
    fn add(self: *Regex, list: []u32, slots: []usize, n_in: usize, pc0: u32, ts: []const usize, s: []const u8, pos: usize, step: u32) usize {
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
    for (src, 0..) |x, i| dst[i] = x;
}

/// 编译一个正则；用完 deinit
pub fn compile(a: mem.Allocator, pattern: []const u8) Error!Regex {
    var c = Compiler{ .a = a, .p = pattern };
    defer c.prog.deinit(a);
    defer c.classes.deinit(a);
    try c.emit(.{ .op = .save, .a = 0 });
    try c.alt();
    if (c.i != pattern.len) return error.syntax;
    try c.emit(.{ .op = .save, .a = 1 });
    try c.emit(.{ .op = .match });
    // 跑的时候用的内存一次分配好：两块（u32 的线程表 / 标记 / 栈，usize 的槽），再切成各部分
    const n = c.prog.len();
    const groups = c.groups + 1;
    const ns = 2 * groups;
    const ints = try mem.alloc(a, u32, 3 * n + 2 * n + 2);
    errdefer mem.free(a, ints);
    const slots = try mem.alloc(a, usize, 2 * n * ns + ns + (2 * n + 3) * ns);
    errdefer mem.free(a, slots);
    const prog = try c.prog.to_owned_slice(a);
    errdefer mem.free(a, prog);
    const classes = try c.classes.to_owned_slice(a);
    return Regex{
        .prog = prog,
        .classes = classes,
        .groups = groups,
        .ints = ints,
        .slots = slots,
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

// 递归下降地解析、边解析边出指令（Thompson 构造）
const Compiler = struct {
    a: mem.Allocator,
    p: []const u8,
    i: usize = 0,
    groups: usize = 0,
    prog: collections.List(Inst) = .{},
    classes: collections.List(Class) = .{},

    fn emit(self: *Compiler, in: Inst) Error!void {
        if (self.prog.len() >= 100000) return error.too_big;
        try self.prog.push(self.a, in);
    }
    fn here(self: *Compiler) u32 {
        return self.prog.len() as u32;
    }

    // a|b|c
    fn alt(self: *Compiler) Error!void {
        const start = self.here();
        try self.concat();
        if (self.i >= self.p.len or self.p[self.i] != '|') return;
        // 整段换成 split L1, L2; L1: 左边; jmp END; L2: 右边
        self.i += 1;
        try self.insert(start, .{ .op = .split, .a = start + 1, .b = 0 });
        const j = self.here();
        try self.emit(.{ .op = .jmp });
        self.prog.items[start as usize].b = self.here();
        try self.alt();
        self.prog.items[j as usize].a = self.here();
    }

    fn concat(self: *Compiler) Error!void {
        while (self.i < self.p.len and self.p[self.i] != '|' and self.p[self.i] != ')') try self.repeat();
    }

    // 一个原子加上后面的 * + ? {m,n}
    fn repeat(self: *Compiler) Error!void {
        const start = self.here();
        try self.atom();
        while (self.i < self.p.len) {
            const c = self.p[self.i];
            var lo: usize = 0;
            var hi: usize = none;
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
                return;
            }
            const lazy = self.i < self.p.len and self.p[self.i] == '?';
            if (lazy) self.i += 1;
            try self.apply(start, lo, hi, lazy);
        }
    }

    // {m} {m,} {m,n}；不是这个写法时按字面的 { 算（同 RE2）
    fn counted(self: *Compiler, lo: *usize, hi: *usize) bool {
        var j = self.i + 1;
        var m: usize = 0;
        var digits = false;
        while (j < self.p.len and self.p[j] >= '0' and self.p[j] <= '9') : (j += 1) {
            m = m * 10 + (self.p[j] - '0') as usize;
            digits = true;
        }
        if (!digits or j >= self.p.len) return false;
        var n = m;
        if (self.p[j] == ',') {
            j += 1;
            n = none;
            var nd = false;
            var v: usize = 0;
            while (j < self.p.len and self.p[j] >= '0' and self.p[j] <= '9') : (j += 1) {
                v = v * 10 + (self.p[j] - '0') as usize;
                nd = true;
            }
            if (nd) n = v;
        }
        if (j >= self.p.len or self.p[j] != '}') return false;
        if (m > 1000 or (n != none and (n > 1000 or n < m))) return false;
        lo.* = m;
        hi.* = n;
        self.i = j + 1;
        return true;
    }

    // 把 [start, here) 的一段重复 lo..hi 次：先复制 lo 份，再是可选的（hi 是 none 时是循环）
    fn apply(self: *Compiler, start: u32, lo: usize, hi: usize, lazy: bool) Error!void {
        const body_len = self.here() - start;
        const body = try mem.alloc(self.a, Inst, body_len as usize);
        defer mem.free(self.a, body);
        for (body, 0..) |*x, k| x.* = self.prog.items[start as usize + k];
        self.prog.items = self.prog.items[0 .. start as usize]; // 先拿掉，按次数重新铺
        var k: usize = 0;
        while (k < lo) : (k += 1) try self.copy(body, start);
        if (hi == none) { // L: split body, END; body; jmp L
            const l = self.here();
            try self.emit(.{ .op = .split });
            try self.copy(body, start);
            try self.emit(.{ .op = .jmp, .a = l });
            self.set_split(l, l + 1, self.here(), lazy);
            return;
        }
        while (k < hi) : (k += 1) { // split body, END 的可选的几份
            const l = self.here();
            try self.emit(.{ .op = .split });
            try self.copy(body, start);
            self.set_split(l, l + 1, self.here(), lazy);
        }
    }

    fn set_split(self: *Compiler, at: u32, body: u32, out: u32, lazy: bool) void {
        self.prog.items[at as usize].a = if (lazy) out else body;
        self.prog.items[at as usize].b = if (lazy) body else out;
    }

    // 一段指令抄到末尾：里面的跳转（原来相对 from）挪到新位置
    fn copy(self: *Compiler, body: []const Inst, from: u32) Error!void {
        const at = self.here();
        for (body) |x| {
            var y = x;
            if (y.op == .jmp or y.op == .split) {
                y.a = y.a - from + at;
                if (y.op == .split) y.b = y.b - from + at;
            }
            try self.emit(y);
        }
    }

    fn insert(self: *Compiler, at: u32, in: Inst) Error!void {
        try self.emit(in);
        var k = self.prog.len() - 1;
        while (k > at as usize) : (k -= 1) self.prog.items[k] = self.prog.items[k - 1];
        self.prog.items[at as usize] = in;
        // 挪了一格：后面的跳转目标大于等于 at 的加一
        for (self.prog.items[(at as usize) + 1 ..]) |*x| {
            if ((x.op == .jmp or x.op == .split) and x.a >= at) x.a += 1;
            if (x.op == .split and x.b >= at) x.b += 1;
        }
    }

    fn atom(self: *Compiler) Error!void {
        if (self.i >= self.p.len) return error.syntax;
        const c = self.p[self.i];
        self.i += 1;
        switch (c) {
            '(' => {
                var capture = true;
                if (self.i + 1 < self.p.len and self.p[self.i] == '?' and self.p[self.i + 1] == ':') {
                    capture = false;
                    self.i += 2;
                }
                var g: u32 = 0;
                if (capture) {
                    self.groups += 1;
                    g = self.groups as u32;
                    try self.emit(.{ .op = .save, .a = 2 * g });
                }
                try self.alt();
                if (self.i >= self.p.len or self.p[self.i] != ')') return error.syntax;
                self.i += 1;
                if (capture) try self.emit(.{ .op = .save, .a = 2 * g + 1 });
            },
            '.' => try self.emit(.{ .op = .any }),
            '^' => try self.emit(.{ .op = .bol }),
            '$' => try self.emit(.{ .op = .eol }),
            '[' => try self.class(),
            '\\' => try self.escape(),
            '*', '+', '?', ')' => return error.syntax,
            else => try self.emit(.{ .op = .byte, .a = c as u32 }),
        }
    }

    fn escape(self: *Compiler) Error!void {
        if (self.i >= self.p.len) return error.syntax;
        const c = self.p[self.i];
        self.i += 1;
        if (c == 'b') return self.emit(.{ .op = .word_b });
        var cls = Class{};
        if (shorthand(c, &cls)) return self.add_class(cls);
        const lit: u8 = switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            else => c,
        };
        return self.emit(.{ .op = .byte, .a = lit as u32 });
    }

    fn add_class(self: *Compiler, cls: Class) Error!void {
        try self.classes.push(self.a, cls);
        try self.emit(.{ .op = .class, .a = (self.classes.len() - 1) as u32 });
    }

    // [abc] [^a-z] [\d_]
    fn class(self: *Compiler) Error!void {
        var cls = Class{};
        var neg = false;
        if (self.i < self.p.len and self.p[self.i] == '^') {
            neg = true;
            self.i += 1;
        }
        var first = true;
        while (true) {
            if (self.i >= self.p.len) return error.syntax;
            var c = self.p[self.i];
            if (c == ']' and !first) break;
            first = false;
            self.i += 1;
            if (c == '\\') {
                if (self.i >= self.p.len) return error.syntax;
                const e = self.p[self.i];
                self.i += 1;
                var sub = Class{};
                if (shorthand(e, &sub)) {
                    for (&cls.bits, 0..) |*w, k| w.* |= sub.bits[k];
                    continue;
                }
                c = switch (e) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    else => e,
                };
            }
            if (self.i + 1 < self.p.len and self.p[self.i] == '-' and self.p[self.i + 1] != ']') {
                const hi = self.p[self.i + 1];
                self.i += 2;
                if (hi < c) return error.syntax;
                cls.range(c, hi);
            } else {
                cls.set(c);
            }
        }
        self.i += 1; // ]
        if (neg) cls.invert();
        return self.add_class(cls);
    }
};

// \d \w \s 和大写的反面
fn shorthand(c: u8, out: *Class) bool {
    switch (c) {
        'd', 'D' => out.range('0', '9'),
        'w', 'W' => {
            out.range('a', 'z');
            out.range('A', 'Z');
            out.range('0', '9');
            out.set('_');
        },
        's', 'S' => {
            out.set(' ');
            out.set('\t');
            out.set('\n');
            out.set('\r');
            out.set(11);
            out.set(12);
        },
        else => return false,
    }
    if (c == 'D' or c == 'W' or c == 'S') out.invert();
    return true;
}

fn is_word(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}
