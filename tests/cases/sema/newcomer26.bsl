// 照直觉写文本拼接、联合体、映射撞到的：拼文本用什么、联合体的分支怎么取值、映射从空的开始、没有的字段列出有哪些
import std.core.mem;
import std.core.collections.list; // #error(S012): is given out by the folder: 'import std.core.collections.{List, RawList};'
import std.core.collections.{HashMap, List};
import std.http;

const Pair = struct { left: i32, right: i32 };

const Shape = union(enum) { circle: f64, square: f64, none };

fn area(s: Shape) f64 {
    return switch (s) {
        circle(r) => 3.14 * r * r, // #error(S002): '.circle => |r| …'
        square => |a| a * a, // #error(S002): a union's prong names a variant: '.square'
        .none => 0
    };
}

fn text(m: usize) void {
    const s = "hello `x`";
    var out: List(u8) = .init(mem.c_allocator());
    defer out.deinit();
    out.push("abc"); // #error(S002): on the end of a List(u8) text goes with 'append_slice(s)'
    out.push($"<li>{m}</li>"); // #error(S002): on the end of a List(u8) it goes with 'print($"…")'
    out.append(s[1..m]); // #error(S012): a piece of text goes on the end with 'append_slice(s)'
    _ = s.find("lo", m); // #error(S010): plain text is looked for with 'index_of_from(needle, from)'
    _ = s.find('l'); // #error(S002): one character is looked for with 's.index_of_byte(c)'
    _ = out.toString(); // #error(S012): the text is 'out.items'
}

// 找错了类型：方法在旁边那个类型上，造它是照字段写
fn web(r: *http.Response) void {
    r.json(1); // #error(S012): *Response has no method 'json': here it's written 'req.respond_json(200, v)' (answering) or 'res.read_json(T, a, limit)' (reading what came back)
    _ = r.status; // #error(S012): Response has no field 'status': it's in 'head', '.head.status'
    _ = http.Client.init(mem.c_allocator()); // #error(S012): Client has no function 'init': it's made of its fields, 'Client{ .io = …, .a = … }'
}

pub fn main() void {
    _ = web;
    const p = Pair{ .left = 1, .right = 2 };
    _ = p.after; // #error(S012): it has 'left', 'right'
    var m: HashMap([]const u8, i32) = .init(mem.c_allocator()); // #error(S012): it starts empty, '= .{};'
    _ = &m;
    _ = area(.none);
    text(3);
}
