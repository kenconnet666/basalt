// 别的语言的写法（第四批）：match、元组、单引号的文本；没 import 就用的模块和容器；List / HashMap 上用下标；
// 方法没带括号；T.init() 而字段都有默认值
import std.core.mem;
import std.core.collections.{HashMap, RawList};

const Shape = enum { circle, square };

const Opts = struct {
    depth: u32 = 0,
    name: []const u8 = "",

    pub fn size(self: *const Opts) usize {
        return self.name.len;
    }

    pub fn deeper(self: *const Opts, by: u32) u32 {
        return self.depth + by;
    }
};

const Needs = struct { depth: u32 };

fn area(s: Shape) i32 {
    return match (s) { // #error(P001): 'match' is written 'switch' here
        .circle => 3,
        .square => 4,
    };
}

fn rust_match(s: Shape) void {
    _ = s;
    match s { // #error(P001): 'match' is written 'switch' here, with the value in parentheses: 'switch (value) { … }'
    }
}

fn literals() void {
    const t = (1, 2); // #error(P001): a tuple is written '.{ a, b }' here (parentheses only group)
    const s = 'hello'; // #error(L004): a character literal holds exactly one code point; use "..." for strings
}

fn not_imported() void {
    io.println("hi"); // #error(S001): unknown name 'io': the module 'std.io' isn't imported here, add 'import std.io;'
    _ = fmt.parse_int(i32, "1", 10); // #error(S001): unknown name 'fmt': the module 'std.core.fmt' isn't imported here, add 'import std.core.fmt;'
    var xs = List(i32).init(mem.c_allocator()); // #error(S001): unknown function 'List': the module 'std.core.collections' exports it, add it to the names imported from there ('import std.core.collections.{…, List};')
    var set: Set(i32) = .{}; // #error(S001): unknown type 'Set': the module 'std.core.collections' exports it, add it to the names imported from there ('import std.core.collections.{…, Set};')
    const io2 = time; // #error(S001): unknown name 'time'
    var m: Mapp(i32) = .{}; // #error(S001): unknown type 'Mapp'
    _ = .{ xs, set, io2, m };
}

fn containers(a: mem.Allocator) void {
    var xs: RawList(i32) = .{};
    defer xs.deinit(a);
    xs.push(a, 1);
    _ = xs[0]; // #error(S002): can't index RawList(i32) itself: its elements are in '.items', write '.items[i]'
    var m: HashMap([]const u8, i32) = .{};
    defer m.deinit(a);
    _ = m["a"]; // #error(S002): look a key up with '.get(key)', store one with '.put(a, key, value)' (it has no 'operator[]')
    _ = Shape.circle[0]; // #error(S002): can't index
}

fn members() void {
    const o = Opts.init(); // #error(S012): Opts has no function 'init': every field has a default, so start from 'Opts{}' (or '.{}' where the type is known)
    const p = Opts{};
    _ = p.size; // #error(S012): 'size' is a method; call it: 'size(…)'
    _ = p.deeper; // #error(S012): 'deeper' is a method; call it: 'deeper(…)'
    const q = Needs.init(); // #error(S012): Needs has no function 'init'
    _ = .{ o, q };
}

pub fn main() void {
    _ = area(.circle);
    rust_match(.circle);
    literals();
    not_imported();
    containers(mem.c_allocator());
    members();
}
