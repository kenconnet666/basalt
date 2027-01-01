// comptime fn：体是编译期的代码（拼列表的 ++、跑到才报的 #compile_error），调它总在编译期算
// #output: to:16 from:16 kind:8 | 5 bytes | 1,2,3 | 24
// #output: 258 772 5
import std.core.fmt;
import std.core.mem;
import std.io;

const Field = struct { name: []const u8, bits: u32 };

comptime fn fields_in(text: []const u8) []const Field {
    var out: []const Field = &.{};
    var it = text.split_whitespace();
    while (it.next()) |one| {
        const pair = one.split_once(":") ?? #compile_error("a field is written 'name:bits', found '" ++ one ++ "'");
        const bits = fmt.parse_int(u32, pair.tail) catch #compile_error($"'{one}' needs a number of bits");
        out = out ++ &[_]Field{.{ .name = pair.head, .bits }};
    }
    return out;
}

comptime fn joined(xs: []const u32) []const u8 {
    var s: []const u8 = "";
    for x in xs { s = if (s.len == 0) $"{x}" else $"{s},{x}"; }
    return s;
}

const Sizes = struct {
    pub comptime fn total(fs: []const Field) u32 {
        var n: u32 = 0;
        for f in fs { n += f.bits; }
        return n;
    }
};

// 一段文字 → 结构体和读写它的函数：跑到才知道的（循环里拼的成员）放在另一个类型函数、comptime fn 里，struct 里只用算好的常量
fn DataOf(comptime fs: []const Field) type {
    var members: [fs.len]#StructField = undefined;
    for f, i in fs, [0..) { members[i] = .{ .name = f.name, .type = #Int(.unsigned, f.bits), .default = null }; }
    return #Struct(&members);
}

fn Layout(comptime text: []const u8) type {
    const fs = fields_in(text);
    const size = Sizes.total(fs) / 8;
    const Data = DataOf(fs);
    return struct {
        pub fn read(raw: *const [size]u8) Data {
            var out: Data = undefined;
            comptime var at: usize = 0;
            for f in comptime fs {
                #field(out, f.name) = mem.read(#Int(.unsigned, f.bits), raw[at..].ptr, .big);
                at += f.bits / 8;
            }
            return out;
        }
    };
}

const header = fields_in("to:16 from:16 kind:8");

pub fn main() void {
    for f in header { io.print($"{f.name}:{f.bits} "); }
    io.print($"| {Sizes.total(header) / 8} bytes | {joined(&.{ 1, 2, 3 })} | ");
    const room: [Sizes.total(fields_in("a:8 b:16"))]u8 = undefined;
    io.println($"{room.len}");
    const raw = [5]u8{ 1, 2, 3, 4, 5 };
    const h = Layout("to:16 from:16 kind:8").read(&raw);
    io.println($"{h.to} {h.from} {h.kind}");
}
