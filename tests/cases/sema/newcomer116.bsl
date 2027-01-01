// 照别的语言的习惯写反射：元组有几个、#params 给的每一项当类型用、参数的元组、缓冲里取一个字节（2027-01-01）
import std.io;

fn many(t: $T) usize {
    return t.len; // #error(S012): how many there are is known from its type, '#fields(#TypeOf(t)).len'
}

fn kinds(comptime list: $L) usize {
    return list.len; // #error(S012): a list of types is 'comptime list: []const type'
}

fn sizes(f: $F) usize {
    _ = f;
    var n: usize = 0;
    for P in #params(F) { n += #size_of(P); } // #error(S018): 'P' is a value here (#Param), its type is 'P.type'
    return n;
}

fn call(f: $F) void {
    var args: #args(F) = undefined; // #error(S001): 'types.ArgsOf(F)' (import std.core.types)
    _ = .{ f, &args };
}

pub fn main() !void {
    _ = many(.{ 1 as u32, "a" }) + kinds(.{ u32, u8 }) + sizes(|x: u32, y: u8| => { _ = .{ x, y }; });
    call(|x: u32| => { _ = x; });
    var buf: [64]u8 = undefined;
    var r = io.BufferedReader.init(io.stdin(), &buf);
    _ = r.take_byte(); // #error(S012): did you mean 'read_byte'?
}
