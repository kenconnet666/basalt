// 别的语言的写法（第三批）：内建类型上别的语言里是方法、这里是另一种写法的；别的库里的方法名；条件里有错时两支照样查
import std.io;
import std.core.fmt;
import std.core.mem;
import std.core.collections.{RawList};

const P = struct { width: i32 = 0 };

fn on_builtin(s: []const u8, ys: []i32, n: i32) void {
    _ = s.length(); // #error(S012): []const u8 has no method 'length': the length is the field 'len', without '()'
    _ = ys.size(); // #error(S012): []i32 has no method 'size': the length is the field 'len', without '()'
    _ = ys.isEmpty(); // #error(S012): []i32 has no method 'isEmpty': write 'xs.len == 0'
    _ = s.charAt(1); // #error(S012): the i-th one is 'xs[i]'
    _ = ys.front(); // #error(S012): the first one is 'xs[0]'
    _ = ys.back(); // #error(S012): the last one is 'xs[^1]'
    _ = s.substring(0, 1); // #error(S012): a part of it is written 'xs[from..to]' ('xs[from..]' runs to the end, 'xs[0..to]' starts at the front)
    _ = n.toString(); // #error(S012): i32 has no method 'toString': a value turns into text inside a $"…" string: $"{x}"
    _ = s.to_string(); // #error(S012): a value turns into text inside a $"…" string
    ys.push(4); // #error(S012): a slice has a fixed length: to add or remove items keep them in a List (std.core.collections)
    ys.forEach(|x| => io.println($"{x}")); // #error(S012): loop over it with 'for x in xs { … }'
    _ = s.concat("d"); // #error(S012): text is put together inside a $"…" string: $"{a}{b}"
    _ = s.toInt(); // #error(S012): write 'fmt.parse_int(i32, s, 10)' (import std.core.fmt)
    _ = s.parseFloat(); // #error(S012): write 'fmt.parse_float(f64, s)' (import std.core.fmt)
    _ = n.length(); // #error(S012): i32 has no method 'length'
    _ = ys.concat(ys); // #error(S012): both, one after the other, in a new one is '.{ xs, ys }.concat(a)'
}

fn other_names(s: []const u8, ys: []i32) void {
    const a = mem.c_allocator();
    var xs: RawList(i32) = .{};
    defer xs.deinit(a);
    xs.extend(a, ys); // #error(S012): RawList(i32) has no method 'extend'; did you mean 'append_slice'?
    xs.addAll(a, ys); // #error(S012): did you mean 'append_slice'?
    xs.reserve(a, 8); // #error(S012): did you mean 'ensure_capacity'?
    _ = xs.to_vec(a); // #error(S012): did you mean 'to_owned_slice'?
    _ = fmt.atoi(s); // #error(S012): module 'fmt' has no 'atoi'; did you mean 'parse_int'?
    _ = fmt.sprintf(a, $"{s}"); // #error(S012): did you mean 'alloc_print'?
    _ = io.read_to_string(s); // #error(S012): module 'io' has no 'read_to_string'; did you mean 'read_file'?
    _ = s.toUpperCase(a); // #error(S012): 's.to_upper_ascii(a)' changes A–Z
    _ = s.equals("abc"); // #error(S012): text is compared with '==' ('a == b')
    _ = s.lstrip(); // #error(S012): did you mean 'trim_start'?
    _ = s.rstrip(); // #error(S012): did you mean 'trim_end'?
    _ = s.rfind("a"); // #error(S012): []const u8 has no method 'rfind'; did you mean 'last_index_of'?
    _ = s.replaceAll(a, "a", "b"); // #error(S012): did you mean 'replace'?
    _ = s.indexOf("a"); // #error(S012): did you mean 'index_of'?
}

// 条件里报过错：它留下的占位值不算“编译期就知道”，两支照样查（以前照 false 跳过 then 那支，里面的错一条也不报）
fn both_branches(p: P) i32 {
    const n: i32 = 1;
    if (p.widht == 0) { // #error(S012): P has no field 'widht'; did you mean 'width'?
        n += 1; // #error(S009): 'n' is declared 'const': declare it with 'var' to change it
    } else {
        n += 2; // #error(S009): 'n' is declared 'const'
    }
    if (n > 0 and p.width == nope) { // #error(S001): unknown name 'nope'
        n += 3; // #error(S009): 'n' is declared 'const'
    }
    const k = if (p.width == nope2) // #error(S001): unknown name 'nope2'
        wrong1 // #error(S001): unknown name 'wrong1'
    else
        4;
    const ok = p.width == nope3 // #error(S001): unknown name 'nope3'
        and wrong2; // #error(S001): unknown name 'wrong2'
    _ = .{ k, ok };
    return n;
}

pub fn main() void {
    var ys = [_]i32{ 1, 2 };
    on_builtin("abc", &ys, 3);
    other_names("abc", &ys);
    _ = both_branches(.{});
}
