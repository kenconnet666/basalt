//*
{v:?}：什么值都能写出来看，样子照它的字面量——结构体 Point{ .x = 1, .y = 2 }、联合 Shape{ .circle = 3 }、枚举 .red、字符串带引号和转义、
数组和切片 [1, 2]、可选是值或者 null、错误 error.not_found。给人看的（日志、测试、调试），不保证能读回来。

- 写了 format 的类型照它自己的写（时间、大整数）；
- 装东西的容器（有 as_slice 或者 iter 的：List、Deque、HashMap、Set）写里面的元素 [1, 2]，键值对写 {"a": 1}；
- 指针只写地址，不跟过去（指回自己的结构体不会转不完）；函数写 fn。
*//

import std.core.io;
import .index.{
    Spec, write_bool, write_f32, write_f64, write_float, write_int, write_uint, write_int_wide, write_uint_wide
};

pub fn write_debug(w: io.Writer, v: *const $T) !void {
    const kind = #type_kind(T);
    if (kind == .void) {
        try w.write("{}");
    } else if (kind == .bool) {
        try w.write(if (v.* as bool) "true" else "false");
    } else if (kind == .int) {
        if (#bits(T) > 64) { // as：distinct 的不自己转
            if (#is_signed(T)) try write_int_wide(w, v.* as i512, .{}) else try write_uint_wide(w, v.* as u512, .{});
        } else if (#is_signed(T)) {
            try write_int(w, v.* as i64, .{});
        } else {
            try write_uint(w, v.* as u64, .{});
        }
    } else if (kind == .float or kind == .decimal or kind == .fixed) {
        try w.print($"{v.*}");
    } else if (kind == .enum_) {
        if (#has_method(T, "has_all")) return write_flags(w, v.*);
        try w.write(".");
        try w.write(#tag_name(v.*));
    } else if (kind == .error_set) {
        try w.write("error.");
        try w.print($"{v.*}");
    } else if (kind == .optional) {
        if (v.*) |x| try write_debug(w, &x) else try w.write("null");
    } else if (kind == .error_union) {
        if (v.*) |x| try write_debug(w, &x) else |e| try write_debug(w, &e);
    } else if (kind == .slice) {
        if (#elem(T) == u8) try write_quoted(w, v.*) else try write_items(w, v.*);
    } else if (kind == .array) {
        try write_items(w, v.*[0..]);
    } else if (kind == .vector) {
        try write_vector(w, v.*);
    } else if (kind == .struct_) {
        try write_struct(w, v);
    } else if (kind == .union_) {
        try write_union(w, v);
    } else if (kind == .pointer) {
        try w.write("0x");
        try write_uint(w, #int_from_ptr(v.*) as u64, .{ .base = 16 });
    } else if (kind == .function or kind == .closure) {
        try w.write("fn");
    } else {
        try w.write(#type_name(T));
    }
}

/// {v}、{v:.2}：v 是向量，或者写了格式的一串数（数组、切片）——[1.00, 2.50]，每个数都照 spec 写
pub fn write_numbers(w: io.Writer, v: $T, spec: Spec) !void {
    if (comptime #type_kind(T) == .vector) return write_numbers(w, lanes_of(v), spec);
    try w.write("[");
    for x, i in v, [0..) {
        if (i > 0) try w.write(", ");
        try write(w, x, spec);
    }
    try w.write("]");
}

/// 一个值照 spec 写，同插值里的 {v:…}。给“里面装着别的值”的类型用（上了色的、补了单位的）：自己的 format 收到 spec，转给它
///     pub fn format(self: Tagged(T), w: io.Writer, spec: fmt.Spec) !void { try w.write("#"); try fmt.write(w, self.value, spec); }
@also_called("format_value", "write_value", "format_to", "write_formatted")
pub fn write(w: io.Writer, v: $T, spec: Spec = .{}) !void {
    const kind = comptime #type_kind(T); // distinct 的照底下的类型写
    if (comptime T == []const u8 or T == []u8 or T == [:0]const u8) return write_str(w, v, spec);
    if (kind == .bool) return write_bool(w, v as bool, spec);
    if (kind == .float) {
        if (#bits(T) == 32) return write_f32(w, v as f32, spec);
        if (#bits(T) == 64) return write_f64(w, v as f64, spec);
        return write_float(w, v, spec);
    }
    if (kind == .int) {
        if (#is_signed(T))
            return if (#bits(T) > 64) write_int_wide(w, v as i512, spec) else write_int(w, v as i64, spec);
        return if (#bits(T) > 64) write_uint_wide(w, v as u512, spec) else write_uint(w, v as u64, spec);
    }
    if (comptime #has_method(T, "format")) {
        if (comptime #params(T.format).len == 3) return v.format(w, spec);
    } else if (kind == .enum_ and comptime !#has_method(T, "has_all")) return write_str(w, #tag_name(v), spec);
    return w.print($"{v}"); // 别的照编译器认的来；印不了的它会说
}

fn lanes_of(v: #Vector($N, $E)) [N]E {
    return v as [N]E;
}

// 位标志：选了哪几位，照字面量写（.{ .bold, .italic }）；一位没选是 .{}
fn write_flags(w: io.Writer, v: $T) !void {
    var many: u32 = 0;
    for f in #fields(T) {
        if (v as u64 & f.value as u64 == 0) continue;
        try w.write(if (many == 0) ".{ ." else ", .");
        try w.write(f.name);
        many += 1;
    }
    try w.write(if (many == 0) ".{}" else " }");
}

// 类型自己写的 format：格式说明那个参数可以不收
fn write_own(w: io.Writer, v: *const $T) !void {
    if (comptime #params(T.format).len == 2) return v.format(w) else return v.format(w, .{});
}

fn write_struct(w: io.Writer, v: *const $T) !void {
    if (comptime #has_method(T, "format")) return write_own(w, v);
    if (comptime #has_method(T, "as_slice")) {
        const xs = v.as_slice();
        return write_debug(w, &xs);
    }
    if (comptime #has_method(T, "iter")) {
        if (#params(T.iter).len == 1) return write_each(w, v);
    }
    const name = #type_name(T);
    try w.write(if (#is_anon(T) or name.starts_with("struct {")) "." else name); // 就地写的、没起名字的也是 .{ … }
    try w.write("{");
    for f, i in #fields(T), [0..) {
        try w.write(if (i == 0) " " else ", ");
        if (f.name[0] < '0' or f.name[0] > '9') { // 元组的元素没有名字
            try w.write(".");
            try w.write(f.name);
            try w.write(" = ");
        }
        const x = #field(v.*, f.name); // 按位排的字段取不了地址：先读出来
        try write_debug(w, &x);
    }
    try w.write(if (#fields(T).len == 0) "}" else " }");
}

// 没有名字的联合（A | B）：它的类型名就是各项用 " | " 连起来
pub fn is_unnamed(T: type) bool {
    const first = #fields(T)[0].name;
    const name = #type_name(T);
    return name.starts_with(first) and name[first.len..].starts_with(" | ");
}

fn write_union(w: io.Writer, v: *const $T) !void {
    if (comptime #has_method(T, "format")) return write_own(w, v);
    if (!#is_tagged(T)) return w.write(#type_name(T)); // 不带标签的：不知道现在是哪个
    const bare = comptime is_unnamed(T); // 它的字面量就是里面的值
    if (!bare) {
        try w.write(#type_name(T));
        try w.write("{ .");
        try w.write(#tag_name(v.*));
    }
    for f in #fields(T) {
        if (#tag_name(v.*) == f.name) {
            if (f.type != void) {
                if (!bare) (try w.write(" = "));
                try write_debug(w, &#field(v.*, f.name));
            }
        }
    }
    if (!bare) (try w.write(" }"));
}

fn write_vector(w: io.Writer, v: #Vector($N, $E)) !void {
    const xs = v as [N]E;
    return write_items(w, xs[0..]);
}

fn write_items(w: io.Writer, xs: []const $T) !void {
    try w.write("[");
    for *x, i in xs, [0..) {
        if (i > 0) try w.write(", ");
        try write_debug(w, x);
    }
    try w.write("]");
}

// 有 iter 的容器：[1, 2]；键值对写 {"a": 1}
fn write_each(w: io.Writer, v: *const $T) !void {
    var it = v.iter();
    const Item = #elem(#TypeOf(it.next()));
    const by_pointer = #type_kind(Item) == .pointer;
    const E = if (by_pointer) #elem(Item) else Item;
    const pairs = #type_kind(E) == .struct_ and #has_field(E, "key") and #has_field(E, "value");
    try w.write(if (pairs) "{" else "[");
    var first = true;
    while (it.next()) |x| {
        if (!first) try w.write(", ");
        first = false;
        const e: *const E = if (by_pointer) x else &x;
        if (pairs) {
            try write_debug(w, &e.key);
            try w.write(": ");
            try write_debug(w, &e.value);
        } else {
            try write_debug(w, e);
        }
    }
    try w.write(if (pairs) "}" else "]");
}

// 开头这个字占几个字节；不是 UTF-8 的是 0
fn sequence(s: []const u8) usize {
    const c = s[0];
    const n: usize = if (c < 0x80) 1 else if (c >= 0xc2 and c < 0xe0) 2 else if (c >= 0xe0 and c < 0xf0) 3
        else if (c >= 0xf0 and c < 0xf5) 4 else 0;
    if (n < 2) return n;
    if (s.len < n) return 0;
    // 第二个字节的范围多一层限制：过长的写法、代理区、超过 U+10FFFF
    if ((c == 0xe0 and s[1] < 0xa0) or (c == 0xed and s[1] > 0x9f)
        or (c == 0xf0 and s[1] < 0x90) or (c == 0xf4 and s[1] > 0x8f)) return 0;
    for x in s[1..n] {
        if (x & 0xc0 != 0x80) return 0;
    }
    return n;
}

// 带引号；引号、反斜杠、换行、别的控制字符转义，不是 UTF-8 的字节写 \xNN
fn write_quoted(w: io.Writer, s: []const u8) !void {
    try w.write("\"");
    var from: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = sequence(s[i..]);
        const plain = n > 1 or (n == 1 and s[i] >= 0x20 and s[i] != 0x7f and s[i] != '"' and s[i] != '\\');
        if (plain) {
            i += n;
            continue;
        }
        try w.write(s[from..i]);
        switch (s[i]) {
            '"' => try w.write("\\\""),
            '\\' => try w.write("\\\\"),
            '\n' => try w.write("\\n"),
            '\r' => try w.write("\\r"),
            '\t' => try w.write("\\t"),
            else => {
                try w.write("\\x");
                try write_uint(w, s[i], .{ .base = 16, .width = 2, .zero = true });
            },
        }
        i += 1;
        from = i;
    }
    try w.write(s[from..]);
    try w.write("\"");
}

const Tag = struct { n: u32, pub fn format(self: Tag, w: io.Writer) !void { try w.print($"#{self.n}"); } };
const Hue = enum { red, green };

fn Boxed(T: type) type {
    return struct {
        v: T,

        pub fn format(self: Self, w: io.Writer, spec: Spec) !void {
            try w.write("<");
            try write(w, self.v, spec);
            try w.write(">");
        }
    };
}

fn boxed(v: $T) Boxed(T) { return .{ .v }; }

test "fmt.write：照格式写一个值——装着别的值的类型把 spec 转给里面的" {
    var buf: [200]u8 = undefined;
    const got = try buf_print(
        &buf,
        $"{boxed("ab"):>5} {boxed(7 as u8):03} {boxed(-3 as i64)} {boxed(2.5 as f64):.2} {boxed(true)} {boxed(Hue.green):^7} {boxed(Tag{ .n = 4 })} {boxed(boxed(255 as u32)):x}"
    );
    try #expect(got == "<   ab> <007> <-3> <2.50> <true> < green > <#4> <<ff>>");
}
