//*
调试器里的算式和条件：p 后面写的（n + 1、w * 0.5、(ratio * 100) as i32、maybe ?? 0、xs[1..3]、flags & 0xff、1 << n）、
断点的条件（i == 2 and !done、name == "mail"、color != .blue、shape is .circle、r is not error.eof）、set 右边的值。
只读，不执行赋值；整数带溢出检查，有一边是小数就按小数算。优先级照语言的（位运算比比较紧：flags & 4 != 0 是 (flags & 4) != 0）。
值的路径（p.items[2].name）在 values.bsl 的 value_at；调程序里的函数在 call.bsl。
*//

import std.core.mem;
import std.core.fmt;
import std.core.math;
import std.core.time;
import std.core.collections.{List, RawList};
import std.io;

const CondOp = enum {
    eq, ne, lt, le, gt, ge,

    // 左边和右边比出来是 -1、0、1，这个比较成不成立
    fn holds(self: CondOp, order: i32) bool {
        return switch (self) {
            .eq => order == 0,
            .ne => order != 0,
            .lt => order < 0,
            .le => order <= 0,
            .gt => order > 0,
            .ge => order >= 0,
        };
    }
};

// 向量、短的一串数（[3]f32）：整个参加运算，逐个分量算；和一个数算时那个数用在每个分量上
const Lanes = struct {
    at: [16]f64 = #zero([16]f64),
    len: usize = 0,

    fn map(self: *const Lanes, f: Fn(f64) f64) Lanes {
        var out = self.*;
        for *x in out.at[0..out.len] { x.* = f(x.*); }
        return out;
    }
};

// 算式里的一个数。枚举、指针当整数用
pub const Num = union(enum) {
    int: i64,
    float: f64,
    bool_: bool,
    lanes: Lanes,

    pub fn whole(self: Num) ?i64 {
        return switch (self) {
            .int => |n| n,
            .bool_ => |yes| if (yes) 1 else 0,
            .float, .lanes => null,
        };
    }

    pub fn real(self: Num) f64 {
        return switch (self) {
            .int => |n| n as f64,
            .bool_ => |yes| if (yes) 1.0 else 0.0,
            .float => |x| x,
            .lanes => math.nan,
        };
    }

    pub fn truthy(self: Num) bool {
        return switch (self) {
            .int => |n| n != 0,
            .bool_ => |yes| yes,
            .float => |x| x != 0,
            .lanes => false,
        };
    }
};

fn name_char(ch: u8) bool {
    // $：先算出来的调用结果的名字（call.bsl 的 unchain）
    return ch >= '0' and ch <= '9' or ch >= 'a' and ch <= 'z' or ch >= 'A' and ch <= 'Z' or ch == '_' or ch == '$'
        or ch >= 128;
}

// 算式：+ - * / %、<< >> & ^ | ~（只对整数）、括号、比较、is / is not、! and or、as 数的类型、?? 和 catch（左边是空的 / 是个错误时用右边）。
// 整数带溢出检查；有一边是小数就按小数算
pub const Expression = struct {
    d: *Debugger,
    a: mem.Allocator,
    vars: ?[]const LocalValue, // null：只查写法（下断点时还没停在那一帧）
    rest: []const u8,
    calls: bool = false, // 人自己敲的式子：里面的调用能去调被调试程序的函数（自动算的条件、监视、悬停不调）

    fn take(self: *Expression, token: []const u8) bool {
        self.rest = trim(self.rest);
        if (!self.rest.starts_with(token)) return false;
        self.rest = self.rest[token.len..];
        return true;
    }

    // 一个词（and、or、as、catch）：后面不能紧跟着名字的字符
    fn take_word(self: *Expression, word: []const u8) bool {
        self.rest = trim(self.rest);
        if (!self.rest.starts_with(word)) return false;
        if (self.rest.len > word.len and name_char(self.rest[word.len])) return false;
        self.rest = self.rest[word.len..];
        return true;
    }

    // 开头的一串名字、点、下标（一个值的路径，或者一个数）。路径里的 .!（取可空里的值）、.*（指针指着的）也算：
    // 紧跟在点后面的 ! 和 *（size.! + 1、p.*.x；数的后面不算：1.*2 是乘法）
    fn word(self: *Expression) []const u8 {
        self.rest = trim(self.rest);
        const number = self.rest.len != 0 and self.rest[0] >= '0' and self.rest[0] <= '9';
        var i: usize = 0;
        while (i < self.rest.len) : (i += 1) {
            const ch = self.rest[i];
            if (ch == '[' and !number and i != 0) { // 下标、键整个算进来：xs[i + 1]、m["a b"]
                i = closing(self.rest, i) ?? break;
                continue;
            }
            const after_dot = !number and i != 0 and self.rest[i - 1] == '.' and (ch == '!' or ch == '*');
            if (!(name_char(ch) or ch == '.' or after_dot)) break;
        }
        return self.rest[0..i];
    }

    // 开头是一次调用、还接着往下走的（m.get(k).x）：先算出来，换成一个局部变量的名字
    fn unchained(self: *Expression, compared: bool) !void {
        const vars = self.vars ?? {
            self.rest = skip_calls(self.a, self.rest);
            return;
        };
        const c = try unchain(self.d, self.a, vars, self.rest, self.calls, compared);
        self.vars = c.vars;
        self.rest = c.text;
    }

    fn atom(self: *Expression, depth: u32) !Num {
        if (depth >= 48) return error.bad_state;
        try self.unchained(false);
        if (self.take("(")) {
            const n = try self.either(depth + 1);
            if (!self.take(")")) return error.bad_state;
            return n;
        }
        const w = self.word();
        // 式子里的一次调用（list.len() - 1、ages.get(k) + 1、#tag_name(x)）：整段交给 called
        var open: ?usize = null;
        if (w.len == 0 and self.rest.len != 0 and self.rest[0] == '#') {
            var i: usize = 1;
            while (i < self.rest.len and name_char(self.rest[i])) i += 1;
            if (i < self.rest.len and self.rest[i] == '(') open = i;
        } else if (w.len != 0
                and !(w[0] >= '0' and w[0] <= '9')
                and self.rest.len > w.len
                and self.rest[w.len] == '(') {
            open = w.len;
        }
        if (open) |at| {
            const close = closing(self.rest, at) ?? return error.bad_state;
            const text = self.rest[0 .. close + 1];
            self.rest = self.rest[close + 1 ..];
            return if (self.vars == null) Num{ .int = 0 } else self.called(text);
        }
        if (w.len == 0) return error.bad_state;
        self.rest = self.rest[w.len..];
        if (w[0] >= '0' and w[0] <= '9') {
            if (fmt.parse_int(i64, w, 0)) |n| return .{ .int = n } else |_| {}
            return .{ .float = fmt.parse_float(f64, w) catch return error.bad_state };
        }
        if (w == "true") return .{ .bool_ = true };
        if (w == "false") return .{ .bool_ = false };
        if (w == "null") return .{ .int = 0 };
        if (self.vars == null) {
            var path = ValuePath{ .rest = w };
            while (try path.next()) |_| {}
            if (self.take("??") or self.take_word("catch")) _ = try self.unary(depth + 1);
            return .{ .int = 0 };
        }
        // 可空、指针、没出错的错误联合后面的数自己穿过去（maybe == 3）；空的是 0（p != null）
        var v = try value_at(self.d, self.a, self.vars, w);
        var got: ?Num = null;
        var failed = false; // 是个错误（!T 里装的是 error.x）
        for _ in [0..8) {
            if (float_of(self.d, v)) |x| {
                got = .{ .float = x };
                break;
            }
            if (v.number) |n| {
                got = if (v.type_name == "bool") Num{ .bool_ = n != 0 } else Num{ .int = n };
                break;
            }
            if (lanes_of(self.d, self.a, v)) |many| {
                got = .{ .lanes = many };
                break;
            }
            if (v.text == "null") break;
            if (v.text.starts_with("error.")) {
                failed = true;
                break;
            }
            v = inner(self.d, self.a, v.name, v.ref) ?? return error.bad_state;
        }
        if (self.take("??") or self.take_word("catch")) {
            const other = try self.unary(depth + 1);
            return got ?? other;
        }
        if (failed) return error.bad_state;
        return got ?? Num{ .int = 0 };
    }

    // 一次调用的值当数用。调试器自己答得上来的（值.len()、表.get(键)、#tag_name：call.bsl 的 known_call）哪里都行；
    // 被调试程序里的函数只在人自己敲的式子里调（calls），它没有这个函数时再问 known_call
    fn called(self: *Expression, text: []const u8) !Num {
        const vars = self.vars.!;
        var got: ?Evaluation = null;
        if (self.calls) {
            if (call_text(self.d, self.a, vars, text)) |found| {
                got = found;
            } else |e| {
                if (e != error.not_found and e != error.ambiguous) return e;
            }
        }
        const v = got ?? known_call(self.d, self.a, vars, text) ?? {
            self.d.why = no_call(self.a, text, self.calls);
            return error.not_found;
        };
        if (v.local) |l| {
            if (float_of(self.d, l)) |x| return .{ .float = x };
            if (l.number) |n| return if (l.type_name == "bool") Num{ .bool_ = n != 0 } else Num{ .int = n };
        }
        if (v.text == "true") return .{ .bool_ = true };
        if (v.text == "false") return .{ .bool_ = false };
        if (v.text == "null") return .{ .int = 0 };
        if (fmt.parse_int(i64, v.text, 10)) |n| return .{ .int = n } else |_| {}
        return .{ .float = fmt.parse_float(f64, v.text) catch return error.bad_state };
    }

    fn unary(self: *Expression, depth: u32) !Num {
        if (depth >= 48) return error.bad_state;
        self.rest = trim(self.rest);
        if (self.rest.starts_with("!") and !self.rest.starts_with("!=")) {
            self.rest = self.rest[1..];
            return .{ .bool_ = !(try self.unary(depth + 1)).truthy() };
        }
        if (self.take("-")) {
            const x = try self.unary(depth + 1);
            if (x == .float) return .{ .float = -x.float };
            if (x is .lanes many) return .{ .lanes = many.map(|n| => -n) };
            return .{ .int = #checked_sub(0 as i64, x.whole().!) ?? return error.bad_state };
        }
        if (self.take("+")) return self.unary(depth + 1);
        if (self.take("~")) { // 按位取反：只对整数
            const x = try self.unary(depth + 1);
            if (self.vars == null) return x;
            return .{ .int = ~(x.whole() ?? return error.bad_state) };
        }
        var x = try self.atom(depth);
        while (self.take_word("as")) {
            const name = self.word();
            if (name.len == 0) return error.bad_state;
            self.rest = self.rest[name.len..];
            x = try cast(x, name);
        }
        return x;
    }

    fn product(self: *Expression, depth: u32) !Num {
        var x = try self.unary(depth);
        while (true) {
            const op: u8 = if (self.take("*")) '*'
                else if (self.take("/")) '/'
                else if (self.take("%")) '%'
                else return x;
            const y = try self.unary(depth);
            if (self.vars != null) x = try arith(op, x, y);
        }
    }

    fn sum(self: *Expression, depth: u32) !Num {
        var x = try self.product(depth);
        while (true) {
            const op: u8 = if (self.take("+")) '+' else if (self.take("-")) '-' else return x;
            const y = try self.product(depth);
            if (self.vars != null) x = try arith(op, x, y);
        }
    }

    // 移位：<< >>（>> 带符号；移的位数要在 0..63）
    fn shifted(self: *Expression, depth: u32) !Num {
        var x = try self.sum(depth);
        while (true) {
            const left = if (self.take("<<")) true else if (self.take(">>")) false else return x;
            const y = try self.sum(depth);
            if (self.vars == null) continue;
            const l = x.whole() ?? return error.bad_state;
            const r = y.whole() ?? return error.bad_state;
            if (r < 0 or r > 63) return error.bad_state;
            x = .{ .int = if (left) #bit_cast(i64, #bit_cast(u64, l) << (r as u64)) else l >> (r as u64) };
        }
    }

    // 位运算：& 比 ^ 紧，^ 比 | 紧（照语言的，同 C、Rust）；都比比较紧
    fn bits(self: *Expression, depth: u32, level: u32) !Num {
        var x = if (level == 0) try self.shifted(depth) else try self.bits(depth, level - 1);
        const op: []const u8 = if (level == 0) "&" else if (level == 1) "^" else "|";
        while (true) {
            self.rest = trim(self.rest);
            if (self.rest.starts_with("|>") or !self.take(op)) return x; // |> 是管道，不是或
            const y = if (level == 0) try self.shifted(depth) else try self.bits(depth, level - 1);
            if (self.vars == null) continue;
            const l = x.whole() ?? return error.bad_state;
            const r = y.whole() ?? return error.bad_state;
            x = .{ .int = if (level == 0) l & r else if (level == 1) l ^ r else l | r };
        }
    }

    // 值 == "文字" / .成员 / error.名字 / null：按名字和内容比（compare_named）；值 is .成员、值 is not error.名字 是同一回事的另一种写法
    // （语言里判断联合装的是哪一种）。不是这种写法是 null，什么都没读走
    fn named(self: *Expression) !?bool {
        const left = self.word();
        if (left.len == 0 or (left[0] >= '0' and left[0] <= '9')) return null;
        var after = trim(self.rest[left.len..]);
        var op: []const u8 = "";
        if (after.starts_with("==") or after.starts_with("!=")) {
            op = after[0..2];
            after = trim(after[2..]);
        } else if (after.starts_with("is") and after.len > 2 and !name_char(after[2])) {
            op = "==";
            after = trim(after[2..]);
            if (after.starts_with("not") and after.len > 3 and !name_char(after[3])) {
                op = "!=";
                after = trim(after[3..]);
            }
        } else {
            return null;
        }
        var n: usize = 0;
        if (after.starts_with("\"")) {
            n = (after[1..].index_of_byte('"') ?? return error.bad_state) + 2;
        } else if (after.starts_with("null") and (after.len == 4 or !name_char(after[4]))) {
            n = 4;
        } else if (after.starts_with("error.")
                or (after.len >= 2 and after[0] == '.' and !(after[1] >= '0' and after[1] <= '9'))) {
            n = if (after[0] == '.') 1 else 6;
            while (n < after.len and name_char(after[n])) n += 1;
        } else {
            return null;
        }
        const text = fmt.alloc_print(self.a, $"{left} {op} {after[0..n]}");
        const result = try compare_named(self.d, self.a, self.vars, text);
        if (result == .other) return null;
        self.rest = after[n..];
        return result == .yes;
    }

    // 两边都是日期、时刻、时长的值（post.date > other.date）：按先后比。不是的是 null，什么都没读走
    fn timed(self: *Expression) ?bool {
        const vars = self.vars ?? return null;
        const left = self.word();
        if (left.len == 0 or (left[0] >= '0' and left[0] <= '9')) return null;
        const was = self.rest;
        self.rest = self.rest[left.len..];
        const op = self.compare_op() ?? {
            self.rest = was;
            return null;
        };
        const right = self.word();
        const x = time_value(self.d, self.a, vars, left);
        const y = if (x != null and right.len != 0) time_value(self.d, self.a, vars, right) else null;
        if (x == null or y == null) {
            self.rest = was;
            return null;
        }
        self.rest = self.rest[right.len..];
        return op.holds(if (x < y) -1 else if (x > y) 1 else 0);
    }

    fn compare_op(self: *Expression) ?CondOp {
        return if (self.take("==")) .eq
            else if (self.take("!=")) .ne
            else if (self.take("<=")) .le
            else if (self.take(">=")) .ge
            else if (self.take("<")) .lt
            else if (self.take(">")) .gt
            else null;
    }

    fn compared(self: *Expression, depth: u32) !Num {
        try self.unchained(true);
        if (try self.named()) |yes| return .{ .bool_ = yes };
        if (self.timed()) |yes| return .{ .bool_ = yes };
        const x = try self.bits(depth, 2);
        const op = self.compare_op() ?? return x;
        const y = try self.bits(depth, 2);
        if (x is .lanes l) if (y is .lanes r) if (op == .eq or op == .ne) { // 两个向量：每个分量都一样才算等
            const same = l.at[0..l.len].eql(r.at[0..r.len]);
            return .{ .bool_ = same == (op == .eq) };
        };
        if (x == .lanes or y == .lanes) return if (self.vars == null) x else error.bad_state;
        if (x == .float or y == .float) {
            const l = x.real();
            const r = y.real();
            if (l != l or r != r) return .{ .bool_ = op == .ne }; // NaN 和谁都不等、不分先后
            return .{ .bool_ = op.holds(if (l < r) -1 else if (l > r) 1 else 0) };
        }
        const l = x.whole().!;
        const r = y.whole().!;
        return .{ .bool_ = op.holds(if (l < r) -1 else if (l > r) 1 else 0) };
    }

    fn both(self: *Expression, depth: u32) !Num {
        var x = try self.compared(depth);
        while (self.take_word("and")) {
            const y = try self.compared(depth);
            x = .{ .bool_ = x.truthy() and y.truthy() };
        }
        return x;
    }

    fn either(self: *Expression, depth: u32) !Num {
        var x = try self.both(depth);
        while (self.take_word("or")) {
            const y = try self.both(depth);
            x = .{ .bool_ = x.truthy() or y.truthy() };
        }
        return x;
    }

    // 整条算式：后面不能剩东西
    pub fn all(self: *Expression) !Num {
        const x = try self.either(0);
        const left = trim(self.rest);
        if (left.len != 0) {
            self.d.why = fmt.alloc_print(self.a, $"can't read '{left}'");
            return error.bad_state;
        }
        return x;
    }
};

// 一个值是不是一串数（[3]f32、[4]i32……最多十六个）：读出来。别的是 null
fn lanes_of(d: *Debugger, a: mem.Allocator, v: LocalValue) ?Lanes {
    if (v.ref.element == 0 or v.ref.count < 2 or v.ref.count > 16 or !v.type_name.starts_with("[")) return null;
    if (v.type_name.starts_with("[]") or v.type_name.contains("][")) return null; // 切片、一行行的
    var out = Lanes{ .len = v.ref.count as usize };
    const all = value_elements(d, a, v.ref, 0, out.len) catch return null;
    if (all.len != out.len) return null;
    for x, *to in all, out.at[0..out.len] { to.* = float_of(d, x) ?? (x.number ?? return null) as f64; }
    return out;
}

fn lane(x: *const Num, i: usize) f64 {
    return if (x.* is .lanes many) many.at[i] else x.real();
}

fn arith(op: u8, x: Num, y: Num) !Num {
    if (x == .lanes or y == .lanes) {
        const n = if (x is .lanes l) l.len else y.lanes.len;
        if (y is .lanes r) if (r.len != n) return error.bad_state;
        var out = Lanes{ .len = n };
        for *to, i in out.at[0..n], [0..) {
            to.* = (try arith(op, .{ .float = lane(&x, i) }, .{ .float = lane(&y, i) })).float;
        }
        return .{ .lanes = out };
    }
    if (x == .float or y == .float) {
        const l = x.real();
        const r = y.real();
        return .{ .float = switch (op) {
            '+' => l + r,
            '-' => l - r,
            '*' => l * r,
            '/' => l / r,
            else => l - #trunc(l / r) * r,
        } };
    }
    const l = x.whole().!;
    const r = y.whole().!;
    if ((op == '/' or op == '%') and (r == 0 or (l == -9223372036854775808 and r == -1))) return error.bad_state;
    return .{ .int = switch (op) {
        '+' => #checked_add(l, r) ?? return error.bad_state,
        '-' => #checked_sub(l, r) ?? return error.bad_state,
        '*' => #checked_mul(l, r) ?? return error.bad_state,
        '/' => l / r,
        else => l % r,
    } };
}

// x as 类型：小数的两种、各种宽度的整数（照那个宽度截、带不带符号）、bool
fn cast(x: Num, name: []const u8) !Num {
    if (x == .lanes) return error.bad_state;
    if (name == "f64") return .{ .float = x.real() };
    if (name == "f32") return .{ .float = (x.real() as f32) as f64 };
    if (name == "bool") return .{ .bool_ = x.truthy() };
    var n: i64 = 0;
    switch (x) {
        .float => |f| {
            if (!(f > -9.2e18 and f < 9.2e18)) return error.bad_state; // 装不下、不是数
            n = #trunc(f) as i64;
        },
        else => n = x.whole().!,
    }
    if (name == "usize" or name == "isize" or name == "u64" or name == "i64") return .{ .int = n };
    if (name.len < 2 or (name[0] != 'i' and name[0] != 'u')) return error.bad_state;
    const bits = fmt.parse_int(u32, name[1..], 10) catch return error.bad_state;
    if (bits == 0 or bits > 64) return error.bad_state;
    if (bits == 64) return .{ .int = n };
    const low = #bit_cast(u64, n) & (((1 as u64) << (bits as u64)) - 1);
    if (name[0] == 'i' and (low >> ((bits - 1) as u64)) & 1 != 0)
        return .{ .int = #bit_cast(i64, low | ~(((1 as u64) << (bits as u64)) - 1)) };
    return .{ .int = #bit_cast(i64, low) };
}

// 小数的值：在内存里的照字节读（显示的文字不够准），在寄存器里的照显示的文字解析；不是小数是 null
fn float_of(d: *Debugger, v: LocalValue) ?f64 {
    if (v.type_name != "f64" and v.type_name != "f32") return null;
    if (v.address != 0 and !v.in_register) {
        var raw: [8]u8 = undefined;
        const n: usize = if (v.type_name == "f32") 4 else 8;
        if (os_mem_read(d, v.address, raw[0..n])) {
            if (n == 4) return #bit_cast(f32, mem.read(u32, &raw, .little)) as f64;
            return #bit_cast(f64, mem.read(u64, &raw, .little));
        }
    }
    return fmt.parse_float(f64, v.text) catch null;
}

// 值 == "文字"、值 == .成员、值 == error.名字、值 == null（!= 一样）：按名字和内容比，不是整数的算式。
// other：不是这种写法；unknown：vars 是 null，只查了写法
// 路径 text 是日期、时刻、时长的话：能比先后的数（天、秒、纳秒）；不是的是 null
fn time_value(d: *Debugger, a: mem.Allocator, vars: []const LocalValue, text: []const u8) ?i64 {
    const v = value_at(d, a, vars, text) catch return null;
    const at = v.type_name.last_index_of("std.core.time.") ?? return null;
    return switch (v.type_name[at + "std.core.time.".len ..]) { // 显示的就是它们自己写的样子
        "Date" => (time.Date.parse(v.text) catch return null).to_days(),
        "DateTime" => (time.DateTime.parse(v.text) catch return null).to_unix(),
        "Duration" => (time.Duration.parse(v.text) catch return null).ns as i64,
        else => null,
    };
}

const Named = enum { other, unknown, yes, no };

fn compare_named(d: *Debugger, a: mem.Allocator, vars: ?[]const LocalValue, text: []const u8) !Named {
    var at: ?usize = null;
    for i in [0 .. text.len -| 1) {
        if (text[i + 1] == '=' and (text[i] == '=' or text[i] == '!')) {
            at = i;
            break;
        }
    }
    const op = at ?? return .other;
    const right = trim(text[op + 2 ..]);
    const quoted = right.len >= 2 and right[0] == '"' and right[right.len - 1] == '"';
    const dotted = right.len >= 2 and right[0] == '.' and !(right[1] >= '0' and right[1] <= '9');
    if (!quoted and !dotted and right != "null" and !right.starts_with("error.")) return .other;
    const left = trim(text[0..op]);
    var path = ValuePath{ .rest = left };
    while (try path.next()) |_| {}
    var v = try value_at(d, a, vars ?? return .unknown, left);
    var same = false;
    for _ in [0..8) {
        if (quoted) {
            if (v.type_name.starts_with("[") and v.type_name.ends_with("u8")) {
                same = try text_equals(d, a, v, right[1 .. right.len - 1]);
                break;
            }
        } else if (right == "null") {
            same = v.text == "null" or v.text == "0x0";
            break;
        } else if (v.text == right or (v.text.starts_with(right) and v.text[right.len..].starts_with(" = "))) {
            same = true; // 联合写成 .rect = { … }：只比变体的名字
            break;
        }
        v = inner(d, a, v.name, v.ref) ?? break;
    }
    return if (same == (text[op] == '=')) .yes else .no;
}

// 被调试程序里的 []u8 和一段文字一样不一样（整段读出来比：显示的文字只有头 64 个字节）
fn text_equals(d: *Debugger, a: mem.Allocator, v: LocalValue, want: []const u8) !bool {
    if (v.address == 0) return v.text == fmt.alloc_print(a, $"\"{want}\" len={want.len}"); // 在寄存器里：只有显示的文字
    var header: [16]u8 = undefined;
    if (!os_mem_read(d, v.address, &header)) return error.bad_state;
    if (le_u64(header[8..]) != want.len) return false;
    if (want.len == 0) return true;
    const got = try os_read(d, a, le_u64(header[0..8]), want.len);
    return got == want;
}

/// 断点的条件成立不成立：一条算式（n % 2 == 0、p != null、i > 3 and !done、x * 0.5 < limit），里面可以拿值和文字、枚举成员、
/// 错误的名字比（field == "mail"、color != .blue、r == error.too_big）。不是 0 / false 就是成立。
/// vars 是 null 时只查写法（下断点时还没停在那一帧），结果是 null
pub fn condition(d: *Debugger, a: mem.Allocator, vars: ?[]const LocalValue, text: []const u8) !?bool {
    var expr = Expression{ .d, .a, .vars, .rest = text };
    const result = try expr.all();
    return if (vars == null) null else result.truthy();
}

// 先当成一个值的路径（p.name）；再看是不是切出一段（xs[1..3]）；都不是就当算式（name == "x"、n + 1、i >= 3、w * 0.5）
pub fn evaluate_text(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !Evaluation {
    return evaluate(d, out, vars, input, false);
}

/// 同 evaluate_text；calls：式子里的调用能去调被调试程序的函数（人自己敲的 p total(xs) + 1）
pub fn evaluate(
    d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8, calls: bool
) !Evaluation {
    d.why = "";
    const whole = trim(input);
    if (whole.len >= 3 and whole.starts_with("$\"") and whole.ends_with("\"")) { // $"{x:.2} {name}"：和程序里的插值一样写
        @allow(.deinit) // 在区里
        var written: RawList(u8) = .{};
        try unquote(out, whole[1..], &written);
        const text = try interpolate(d, out, vars, written.items, false);
        return .{ .text = fmt.alloc_print(out, $"{text:?}"), .type_name = "[]const u8" };
    }
    const c = try unchain(d, out, vars, input, calls);
    if (value_at(d, out, c.vars, c.text)) |v| {
        return .{ .text = v.text, .type_name = v.type_name, .local = v };
    } else |_| {}
    if (try part_of(d, out, c.vars, c.text)) |shown| return shown;
    if (outside(c.text, ":")) |colon|
        if (fmt.Spec.parse(trim(c.text[colon + 1 ..]))) |spec| if (colon + 1 < c.text.len) { // 位棋盘:x、mask:08b：和插值里一样写
            const v = try evaluate(d, out, c.vars, c.text[0..colon], calls);
            return .{ .text = try in_spec(d, out, c.vars, trim(c.text[0..colon]), &v, spec), .type_name = v.type_name };
        };
    d.why = ""; // 上面只是试试：哪里不行由算式说
    var expr = Expression{ .d, .a = out, .vars = c.vars, .rest = c.text, .calls };
    return switch (try expr.all()) {
        .int => |n| .{ .text = fmt.alloc_print(out, $"{n}"), .type_name = "i64" },
        .float => |x| .{ .text = fmt.alloc_print(out, $"{x}"), .type_name = "f64" },
        .bool_ => |yes| .{ .text = if (yes) "true" else "false", .type_name = "bool" },
        .lanes => |many| .{
            .text = fmt.alloc_print(out, $"{many.at[0..many.len]:?}"),
            .type_name = fmt.alloc_print(out, $"[{many.len}]f64")
        },
    };
}

/// 把 text 里的 {式子}、{式子:格式} 换成它现在的值，{{ }} 是花括号自己；字符串写的是内容，不带引号。
/// lenient：算不出来的原样留着（日志断点），不然整个不行
pub fn interpolate(
    d: *Debugger, @arena out: mem.Allocator, vars: []const LocalValue, text: []const u8, lenient: bool
) ![]const u8 {
    var to = List(u8).init(out);
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c in .{ '{', '}' } and i + 1 < text.len and text[i + 1] == c) { to.push(c); i += 2; continue; }
        const n = if (c == '{') outside(text[i + 1 ..], "}") else null;
        const close = n ?? { to.push(c); i += 1; continue; };
        const hole = text[i + 1 ..][0..close];
        if (filled(d, out, vars, hole, to.writer())) {} else |e| {
            if (!lenient) return e;
            to.append_slice(text[i .. i + close + 2]);
        }
        i += close + 2;
    }
    return to.to_owned_slice();
}

// 一个洞：式子，冒号后面是格式
fn filled(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, hole: []const u8, w: io.Writer) !void {
    const colon = outside(hole, ":");
    const text = trim(if (colon) |at| hole[0..at] else hole);
    const how = if (colon) |at| hole[at + 1 ..] else "";
    const v = try evaluate(d, out, vars, text, false);
    if (how == "?") return w.write(v.text);
    const spec = fmt.Spec.parse(how) ?? {
        d.why = fmt.alloc_print(out, $"':{how}' isn't a format");
        return error.bad_state;
    };
    return w.write(try in_spec(d, out, vars, text, &v, spec));
}

// v（是 text 算出来的）照格式写：整数、浮点同程序里的插值；数组、结构体要进制的，里面每个数各写各的；别的只管宽度
fn in_spec(
    d: *Debugger, @arena out: mem.Allocator, vars: []const LocalValue, text: []const u8, v: *const Evaluation,
    spec: fmt.Spec
) ![]const u8 {
    var to = List(u8).init(out);
    const w = to.writer();
    if (v.type_name in .{ "[]u8", "[]const u8" }) if (plain_text(out, v.text)) |s| {
        try fmt.write_str(w, s, spec);
        return to.to_owned_slice();
    };
    const plain = spec.width == 0 and !spec.has_precision and spec.base == 0 and !spec.exponent and !spec.plus
        and !spec.comma;
    if (!plain) { // 数照格式写；别的（结构体、枚举）只管宽度
        if (is_whole(v.type_name)) { // 不经算式：那边是 i64，大的无符号数会写成负的。2.0 显示出来也是 2，所以看类型
            if (fmt.parse_int(u128, v.text, 10)) |n| {
                try fmt.write_uint128(w, n, spec);
                return to.to_owned_slice();
            } else |_| {}
            if (fmt.parse_int(i128, v.text, 10)) |n| {
                try fmt.write_int128(w, n, spec);
                return to.to_owned_slice();
            } else |_| {}
        }
        var expr = Expression{ .d, .a = out, .vars, .rest = text, .calls = false };
        if (expr.all()) |x| switch (x) {
            .int => |n| { try fmt.write_int(w, n, spec); return to.to_owned_slice(); },
            .float => |f| { try fmt.write_float(w, f, spec); return to.to_owned_slice(); },
            .bool_ => |b| { try fmt.write_bool(w, b, spec); return to.to_owned_slice(); },
            .lanes => {}
        } else |_| {}
        const how: u8 = switch (spec.base) { 16 => 'x', 8 => 'o', 2 => 'b', else => 0 };
        if (how != 0) return in_base(out, v.text, v.type_name, how);
    }
    try fmt.write_str(w, v.text, spec);
    return to.to_owned_slice();
}

// 给人看的字符串（"a\tb" len=3）里的内容；截断过的（末尾是 ...）照样只给看得见的
fn plain_text(out: mem.Allocator, text: []const u8) ?[]const u8 {
    @allow(.deinit) // 在区里
    var to: RawList(u8) = .{};
    unquote(out, text[0 .. (text.last_index_of("\"") ?? return null) + 1], &to) catch return null;
    return to.items;
}

// 最外面一层的 token 在哪（括号、方括号、引号里的不算）；没有是 null
fn outside(text: []const u8, token: []const u8) ?usize {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i..].starts_with(token)) return i;
        if (text[i] in .{ '"', '\'' }) {
            const quote = text[i];
            i += 1;
            while (i < text.len and text[i] != quote) i += if (text[i] == '\\') 2 else 1;
            if (i >= text.len) return null;
        } else if (text[i] == '(' or text[i] == '[') i = closing(text, i) ?? return null;
    }
    return null;
}

// 数组、切片里的一段：整个是 whole，从第 from 个到第 to 个以前
const Part = struct { whole: LocalValue, name: []const u8, from: usize, to: usize };

// xs[a..b]、xs[a..]、xs[..b]（两头可以是算式），一段里再切一段（xs[a..][0..4]）；不是这种写法是 null
fn range_of(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !?Part {
    const at = last_bracket(input) ?? return null;
    const inside = input[at + 1 .. input.len - 1];
    const dots = outside(inside, "..") ?? return null;
    var cut = (try range_of(d, out, vars, input[0..at])) ?? try whole_of(d, out, vars, input[0..at]);
    const total = cut.to - cut.from;
    const from_text = trim(inside[0..dots]);
    const to_text = trim(inside[dots + 2 ..]);
    const from = if (from_text.len == 0) 0 else try index_at(d, out, vars, from_text);
    const to = if (to_text.len == 0) total else try index_at(d, out, vars, to_text);
    if (from > to or to > total) {
        d.why = fmt.alloc_print(out, $"[{from}..{to}] is outside: it has {total}");
        return error.not_found;
    }
    cut.to = cut.from + to;
    cut.from += from;
    return cut;
}

// 整个的：数组、切片，指针、可空里面的也行
fn whole_of(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, name: []const u8) !Part {
    var whole = try value_at(d, out, vars, name);
    for _ in [0..8) {
        if (whole.ref.count != 0) break;
        whole = inner(d, out, whole.name, whole.ref) ?? return error.not_found;
    }
    return .{ .whole, .name, .from = 0, .to = whole.ref.count as usize };
}

// 末尾那对 [ ] 从哪开始；末尾不是它的是 null
fn last_bracket(input: []const u8) ?usize {
    if (!input.ends_with("]")) return null;
    var at: usize = 0;
    while (at < input.len) : (at += 1) {
        if (input[at] != '[' and input[at] != '(') continue;
        const close = closing(input, at) ?? return null;
        if (close == input.len - 1) return if (input[at] == '[') at else null;
        at = close;
    }
    return null;
}

// 一段写出来：元素一个个列（一次最多 64 个），文字的还是文字；一段里的一个（xs[a..][2]）照原来那一串的第几个看。不是这种写法是 null
fn part_of(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !?Evaluation {
    const cut = (try range_of(d, out, vars, input)) ?? return one_of(d, out, vars, input);
    const whole = &cut.whole;
    const n = cut.to - cut.from;
    const shown = #min(n, 64);
    const items = if (shown == 0) &.{} else try value_elements(d, out, whole.ref, cut.from, shown);
    // 切出来的是切片：[32]u32 的一段是 []u32
    const fixed = whole.type_name.starts_with("[") and !whole.type_name.starts_with("[]");
    const type_name = if (fixed) fmt.alloc_print(
        out, $"[]{whole.type_name[(whole.type_name.index_of("]") ?? 0) + 1 ..]}"
    )
        else whole.type_name;
    if (shown != 0 and type_name in .{ "[]u8", "[]const u8" } and items[0].address != 0)
        if (byte_text(d, out, items[0].address, n as u64)) |text| return .{ .text, .type_name };
    var text = List(u8).init(out);
    text.push('[');
    for v, i in items, [0..) {
        if (i != 0) text.append_slice(", ");
        text.append_slice(v.text);
    }
    text.append_slice(if (shown < n) ", ...]" else "]");
    return .{ .text = text.to_owned_slice(), .type_name };
}

// xs[a..][k]：一段里的第 k 个
fn one_of(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !?Evaluation {
    const at = last_bracket(input) ?? return null;
    const cut = (try range_of(d, out, vars, input[0..at])) ?? return null;
    const k = try index_at(d, out, vars, trim(input[at + 1 .. input.len - 1]));
    if (k >= cut.to - cut.from) {
        d.why = fmt.alloc_print(out, $"[{k}] is outside: it has {cut.to - cut.from}");
        return error.not_found;
    }
    const v = try value_at(d, out, vars, fmt.alloc_print(out, $"{cut.name}[{cut.from + k}]"));
    return .{ .text = v.text, .type_name = v.type_name, .local = v };
}

// u8、i24、usize
fn is_whole(type_name: []const u8) bool {
    return type_name in .{ "usize", "isize" }
        or type_name.len > 1 and type_name[0] in .{ 'u', 'i' } and type_name[1..].all(|c| => c in ['0'..'9']);
}

/// 换个进制看（p/x、p/o、p/b；p/c 是字符）：写出来的值里的整数都换，结构体的字段、数组的元素也换。负的照 type_name 有几位写补码
/// （里头的不知道几位，前面带负号）；小数、文字、地址、长度不动
pub fn in_base(out: mem.Allocator, text: []const u8, type_name: []const u8, how: u8) []const u8 {
    var to = List(u8).init(out);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '"') { // 文字整段照抄
            const from = i;
            i += 1;
            while (i < text.len and text[i] != '"') i += if (text[i] == '\\') 2 else 1;
            i = #min(i + 1, text.len);
            to.append_slice(text[from..i]);
            continue;
        }
        const starts = i == 0 or text[i - 1] in .{ ' ', '[', '(' };
        const from = i;
        while (i < text.len and text[i] not in .{ ' ', ',', ']', ')', '[', '(', '"' }) i += 1;
        if (i == from) { to.push(text[i]); i += 1; continue; }
        const word = text[from..i];
        const n = if (starts) fmt.parse_int(i128, word, 10) catch null else null;
        if (n) |v| based(&to, v, if (word.len == text.len) type_name else "", how) else to.append_slice(word);
    }
    return to.to_owned_slice();
}

fn based(to: *List(u8), v: i128, type_name: []const u8, how: u8) void {
    var n = v;
    if (n < 0 and type_name.len > 1 and type_name[0] == 'i') {
        const bits = fmt.parse_int(u7, type_name[1..], 10) catch 0;
        if (bits != 0) n += 1 as i128 << bits;
    }
    const size = #abs(n);
    if (how == 'c') return if (n >= 32 and n < 127) to.print($"{n} '{size as u32:c}'") else to.print($"{n}");
    if (n < 0) to.push('-');
    switch (how) {
        'x' => to.print($"0x{size:x}"),
        'o' => to.print($"0o{size:o}"),
        'b', 't' => to.print($"0b{size:b}"),
        else => to.print($"{size}"),
    }
}
