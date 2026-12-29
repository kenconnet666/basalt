// 写 TOML 读取器时撞上的：码点转成字节、按名字找枚举的成员、字段的默认值、所有字段的名字
import std.io;
import std.core.fmt;

const Level = enum { debug, info };
const Opts = struct { level: Level = .info, n: i32 };

fn defaults(T: type) usize {
    var n: usize = 0;
    for f in #fields(T) {
        if (comptime f.default) |_| n += 1; // #error(S002): 'f.default' is the value itself, not an optional: ask first, 'if (comptime #has_default(T, f.name)) … f.default …'
    }
    return n;
}

pub fn main() void {
    var buf: [4]u8 = undefined;
    const c: u32 = 0x4f60;
    const n = c.encode_utf8(&buf); // #error(S012): a code point becomes bytes with 'const n = text.encode(c, &buf);'
    const l = #enum_from_name(Level, "info"); // #error(S001): the member with this name is 'fmt.parse_enum(E, s)', null when there's none
    const names = #field_names(Opts); // #error(S001): go through '#fields(T)' when compiling, each has a '.name'
    io.println($"{n} {l} {names} {defaults(Opts)} {fmt.parse_enum(Level, "info") == .info}");
}
