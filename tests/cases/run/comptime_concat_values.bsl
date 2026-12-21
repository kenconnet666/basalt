// 编译期跑的代码里（comptime { … }、类型函数）的 ++：两边可以是检查时还不是常量的字符串（属性里的值、comptime var），解释器拼；
// 结果照样能放进常量表（ORM 的 @Embed 按前缀 + 字段名造列名就是这样）
// #output: h_cty h_zip 2
import std.io;

const Prefix = struct { prefix: ?[]const u8 = null };
const Col = struct { name: []const u8 = "" };
const Address = struct { @Col(.{ .name = "cty" }) city: i32, zip: i32 };
const Customer = struct { id: i64, @Prefix(.{ .prefix = "h_" }) home: Address };

const Names = struct { cols: [8][]const u8, n: usize };

fn columns(P: type, T: type, comptime field: []const u8) Names {
    comptime var out: Names = undefined;
    comptime {
        out.n = 0;
        var prefix: []const u8 = field ++ "_";
        for pf in #fields(P) {
            if (pf.name == field) {
                if (#attr(pf, Prefix)) |p| {
                    if (p.prefix) |x| prefix = x;
                }
            }
        }
        for sf in #fields(T) {
            out.cols[out.n] = prefix ++ (if (#attr(sf, Col)) |c| c.name else sf.name);
            out.n += 1;
        }
    }
    return out;
}

const cols = comptime columns(Customer, Address, "home");

pub fn main() void {
    io.println($"{cols.cols[0]} {cols.cols[1]} {cols.n}");
}
