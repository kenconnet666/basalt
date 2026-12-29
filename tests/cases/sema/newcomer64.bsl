// 写 WebAssembly 沙箱时撞上的叫法：append_many、#field_type、text.is_valid，列出的里面写 5..9；#params 给了不是函数的
import std.core.collections.{List};
import std.core.mem;
import std.core.text;

const Point = struct { x: i32, y: u8 };

fn filled(a: mem.Allocator) void {
    var xs = List(u8).init(a);
    defer xs.deinit();
    xs.append_many(1, 3); // #error(S012): List(u8) has no method 'append_many'; did you mean 'push_n'?
    xs.push_many(1, 3); // #error(S012): List(u8) has no method 'push_many'; did you mean 'push_n'?
}

const kind = #field_type(Point, "y"); // #error(S001): unknown builtin '#field_type': it's 'types.FieldType(T, "name")' (import std.core.types)

fn good(s: []const u8) bool {
    return text.is_valid(s); // #error(S012): module 'text' has no 'is_valid': whether it's valid UTF-8 is 'text.first_invalid(s) == null'
}

fn listed(c: u8) bool {
    if (c in .{ 1, 5..9 }) return true; // #error(P001): a range in this list is 'in [lo..hi)', or 'in [lo..hi]' to take hi too
    if (c in .{ 1, [5..9] }) return true; // #error(P001): write 'in' before an interval in this list: 'in [lo..hi]'
    return "a" in .{ "b", in [1..3] }; // #error(S002): 'in' with a range needs numbers, found []const u8
}

const many = #params(i32).len; // #error(S002): #params takes a function, found the type i32

@inline(.always)
@inline(.never) // #error(P001): '@inline' is written twice here and only one counts: put it all in one
fn small() void {}

// 没人用的泛型也查，猜的类型不算错
fn count(f: $F) usize {
    _ = f;
    var n: usize = 0;
    for p in #params(F) { n += #size_of(p.type); }
    return n;
}
