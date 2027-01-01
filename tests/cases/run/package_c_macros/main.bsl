// #output: 3 5 30 false
// #output: 60 6000 true
// #output: 65538 14 7 slow hello 60
// #output: 2 4 3 61
// #output: 16 12 47
// #output: 9 6
// #output: 0 5 20 quiet
// #output: 12 7 3 2 4096
// #not: wasm32（wasm 上没有 C 的头文件）
// 函数式的宏像函数一样调（类型由 clang 推，2026-12-29 自己定的）；匿名成员里的字段在外面取
import std.io;
import std.core.c;
import sh;

fn times(a: i32, b: i32) i32 { return a * b; }

fn one_more(l: ?*sh.list, x: i32) i32 { return x + l.!.len as i32; } // C 那边的指针都可能是空的

pub fn main() void {
    var l = sh.list{}; // 没写的字段是 0，同 C
    for x in [_]i32{ 5, 25, 30 } { sh.push(&l, x); }
    io.println($"{sh.len(&l)} {sh.first(&l)} {sh.from_end(&l, 0)} {sh.empty(&l) != 0}");
    io.print($"{sh.sum(&l)} ");
    const items = c.slice(l.items, l.len); // 指针加个数 → 切片
    items[1] = 20;
    items[0] = 10;
    io.print($"{sh.fold_from(&l, times, 1)} ");
    const total = sh.count(&l, times, 0);
    sh.clear(&l);
    io.println($"{sh.empty(&l) != 0 and total == 0}");
    var t = sh.tag{ .id = 7 };
    for x in [_]i32{ 60 } { sh.push(&l, x); }
    io.println($"{sh.version(1, 2)} {sh.double_it(7)} {sh.id_of(&t)} {c.span(sh.name_of(sh.SLOW).!)} {c.span(sh.greet().!)} {sh.first(&l)}");
    const fruit: []const u8 = "banana-anna";
    sh.each(&l, one_more);
    io.println($"{sh.type_(&l)} {sh.room(&l)} {sh.count_of(fruit.ptr, 6, 'a')} {sh.first(&l)}");
    c.free(l.items);

    var s = sh.shape{};
    s.set_side(4);
    io.print($"{sh.area(&s)} ");
    s.kind = 1;
    s.set_radius(2);
    io.print($"{sh.area(&s)} ");
    s.kind = 2;
    s.set_w(5);
    s.set_h(8);
    s.data.i()[1] = 7;
    io.println($"{sh.area(&s)}");

    var e = sh.event{};
    e.key().* = .{ .type_ = 1, .code = 9 };
    io.print($"{sh.handle(&e)} ");
    e.set_move(.{ .type_ = 2, .x = 2 }); // 整个放进去也行
    e.move().y = 4;
    io.println($"{sh.handle(&e)}");

    const none: ?*i32 = null;
    const word = "quiet"; // 编译期就知道的文字、[:0]const u8 直接当 C 的字符串交
    const again: [:0]const u8 = c.span(sh.greet().!);
    io.println($"{c.slice(none, 3).len} {sh.length(again)} {sh.shape{ .kind = 20 }.kind} {word[0..sh.length(word) as usize]}");

    var n = sh.named{ .size = 12, .left = 7, .name = .{ 'a', 'b', 0, 0 } };
    n.top = 3;
    const root: ?*sh.list = sh.ROOT;
    io.println($"{n.size} {n.left} {n.top} {sh.wide(&n.name as [*:0]const #elem(#TypeOf(n.name)), null)} {#int_from_ptr(root.!)}");
}
