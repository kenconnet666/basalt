// 枚举字面量（同 Zig 的 enum literal，2026-12-21）：没有类型可落的 .名字 只在编译期有——泛型的参数、$T 的匿名结构体的字段里照样能写，
// #tag_name 读名字，碰到枚举时转成它的成员；放着它（或者类型）的常量在用处直接折掉；签名里只有编译期类型的函数不生成。
// ORM 的关系图靠它：query.one(Company, .{ .from = .company_id })
// #output: from=company_id keys=2 color=1 target=Company name=Made
import std.io;

const Company = struct { id: i64 };
const Color = enum { red, green };

const Rel = struct { target: type, from: []const u8, keys: usize };

fn one(T: type, o: $O) Rel {
    return .{ .target = T, .from = #tag_name(o.from), .keys = o.keys.len };
}

// 几个键：.{ .a, .b } 是字段的简写（.a = a），一串枚举字面量经函数的参数给
fn keys(a: $A, b: $B) [2][]const u8 {
    return .{ #tag_name(a), #tag_name(b) };
}

fn Graph(comptime g: $G) type {
    return struct {
        pub const graph = g;
    };
}

const App = Graph(.{ .User = .{ .company = one(Company, .{ .from = .company_id, .keys = keys(.tenant_id, .id) }) } });

fn pick(comptime c: $C) Color {
    return c; // 落到 Color 上：转成成员
}

fn Make(comptime n: u32) type {
    comptime var fs: [1]#StructField = undefined;
    comptime {
        fs[0] = .{ .name = "a", .type = u32 };
        _ = n;
    }
    return #Struct(&fs);
}

const Made = Make(3); // #Struct 造的类型叫它第一个别名

pub fn main() void {
    const c = pick(.green);
    io.println($"from={App.graph.User.company.from} keys={App.graph.User.company.keys} color={c as u8} target={#type_name(App.graph.User.company.target)} name={#type_name(Made)}");
}
