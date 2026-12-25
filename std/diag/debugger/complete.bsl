//*
调试器里写式子时的补全：监视、调试控制台、断点的条件里打了一半的名字能接成什么。

    const c = d.complete(out, vars, "node.ne", 7);   // c.from 是 5，c.words 里有字段 next

点前面的那一截照现在停着的地方算出值来，给它的字段（指针、可空的看它指着、装着的那个）；容器、切片再给调试器自己答得上来的
.len()、哈希表的 .get( .contains(（call.bsl 的 known_call）。没有点的给局部变量和形参（同名的给最里面那个），
再给程序自己的函数（`p add(1, n)` 能调；std 里的不给：太多）。
只读，不调程序里的函数：点前面是一次调用的不算、不给。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.ascii;
import std.core.collections.{RawList};
import .values.{LocalValue, inner, value_at, value_children, trim};
import .call.{shown_len};
import .containers.{is_map, is_set};

pub const WordKind = enum { variable, parameter, field, method, function };

/// 能接成的一个名字。name 是整个换上去的字（方法、函数带着左括号）；type_name 是它的类型（方法、函数是空的）
pub const Word = struct { name: []const u8, type_name: []const u8 = "", kind: WordKind };

/// [from, at) 是打了一半的名字：选了 words 里的一个就把这一段换成它
pub const Completion = struct { from: usize, words: []const Word = &.{} };

const most_functions: usize = 100;

/// text 的第 at 个字节处能接什么；vars 是现在这一帧的局部变量。字从 out 分配
pub fn complete(
    d: *Debugger, out: mem.Allocator, vars: []const LocalValue, text: []const u8, at: usize
) Completion {
    const upto = text[0..#min(at, text.len)];
    if (in_string(upto)) return .{ .from = upto.len };
    var from = upto.len;
    while (from > 0 and name_byte(upto[from - 1])) from -= 1;
    const typed = upto[from..];
    if (typed.len != 0 and typed[0] >= '0' and typed[0] <= '9') return .{ .from }; // 正在写数
    @allow(.deinit) // 交出去
    var words: RawList(Word) = .{};
    if (from > 0 and upto[from - 1] == '.') {
        const start = path_start(upto[0 .. from - 1]);
        members(d, out, vars, trim(upto[start .. from - 1]), typed, &words);
        return .{ .from, .words = words.items };
    }
    for v in vars {
        if (!fits(v.name, typed) or has(words.items, v.name)) continue;
        words.push(out, .{
            .name = v.name,
            .type_name = v.type_name,
            .kind = if (v.is_param) .parameter else .variable
        });
    }
    if (typed.len == 0) return .{ .from, .words = words.items }; // 什么都没打：函数太多，不给
    @allow(.deinit) // 在区里
    var names: RawList([]const u8) = .{};
    d.functions_like(out, typed, most_functions, &names);
    for name in names.items {
        const call = fmt.alloc_print(out, $"{name}(");
        if (!has(words.items, call)) words.push(out, .{ .name = call, .kind = .function });
    }
    return .{ .from, .words = words.items };
}

// base 这个值的字段、调试器答得上来的方法里 typed 开头的
fn members(
    d: *Debugger, out: mem.Allocator, vars: []const LocalValue, base: []const u8, typed: []const u8,
    words: *RawList(Word)
) void {
    const v = value_at(d, out, vars, base) catch return;
    var at = v; // 指针、可空的看它指着、装着的那个
    for _ in [0..4) {
        const x = inner(d, out, "*", at.ref) ?? break;
        if (x.name == "*") {
            at = x;
            continue;
        }
        // 带标签的联合：现在装着的那一种
        if (fits(x.name, typed)) words.push(out, .{ .name = x.name, .type_name = x.type_name, .kind = .field });
        return;
    }
    const kids: []const LocalValue = if (at.expandable) value_children(d, out, at.ref) catch &.{} else &.{};
    for k in kids {
        if (!name_start(k.name) or !fits(k.name, typed) or has(words.items, k.name)) continue; // 数组的 [0] 不是
        words.push(out, .{ .name = k.name, .type_name = k.type_name, .kind = .field });
    }
    if (shown_len(v.text) != null and fits("len", typed)) {
        // 切片有 len 这个字段，容器的是方法：两样都认，照各自在源码里的写法给
        const slice = v.type_name.starts_with("[]");
        if (!has(words.items, "len")) words.push(out, .{
            .name = if (slice) "len" else "len()", .type_name = "usize", .kind = if (slice) .field else .method
        });
    }
    const map = is_map(v.ref.symbols, out, v.ref.type_index);
    if (map and fits("get", typed)) words.push(out, .{ .name = "get(", .kind = .method });
    if ((map or is_set(v.ref.symbols, out, v.ref.type_index)) and fits("contains", typed))
        words.push(out, .{ .name = "contains(", .kind = .method });
}

fn has(words: []const Word, name: []const u8) bool {
    for w in words { if (w.name == name) return true; }
    return false;
}

// 开头对得上（不分大小写：打 na 也找得到 Name）
fn fits(name: []const u8, typed: []const u8) bool {
    return name.len >= typed.len and ascii.eql_ignore_case(name[0..typed.len], typed);
}

fn name_start(name: []const u8) bool {
    return name.len != 0 and name_byte(name[0]) and !(name[0] >= '0' and name[0] <= '9');
}

fn name_byte(c: u8) bool {
    return c >= 'a' and c <= 'z' or c >= 'A' and c <= 'Z' or c >= '0' and c <= '9' or c == '_' or c >= 128;
}

// 字符串里面不补
fn in_string(s: []const u8) bool {
    var inside = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (inside and s[i] == '\\') i += 1 else if (s[i] == '"') inside = !inside;
    }
    return inside;
}

// s 末尾的那条路径（node.next、xs[i + 1].items、ages["tail"]）从哪起。路径里有调用的给 s.len（空的：算不出来）
fn path_start(s: []const u8) usize {
    var i = s.len;
    while (i > 0) {
        const c = s[i - 1];
        if (c == ')') return s.len;
        if (c == ']') { // 走到配对的左括号
            var depth: usize = 0;
            while (i > 0) {
                i -= 1;
                if (s[i] == ']') depth += 1;
                if (s[i] == '[') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            if (depth != 0) return s.len;
        } else if (name_byte(c) or c == '.' or c == '!' and i >= 2 and s[i - 2] == '.') {
            i -= 1;
        } else {
            break;
        }
    }
    return i;
}

test "补全：打了一半的名字从哪起、点前面的路径从哪起；字符串里、数字后面不补" {
    try #expect(path_start("n + node.next") == 4 and path_start("xs[i + 1].items") == 0);
    try #expect(path_start("!node") == 1 and path_start("a.!") == 0 and path_start("f(x)") == 4);
    try #expect(path_start("m[\"k\"]") == 0 and path_start("x]") == 2);
    try #expect(in_string("name == \"ma") and !in_string("name == \"ma\"") and in_string("\"a\\\""));
    try #expect(fits("Name", "na") and !fits("name", "names") and !name_start("[0]") and name_start("_x"));
}
