// 字段上的 @also_called：写了别的库里的叫法，直接说这里叫什么；C 的字符串印不出来时说用 c.span
import std.io;

const Table = struct {
    @also_called("on_row_click", "on_select")
    on_activate: ?*fn (u64) void = null,
    @also_called("height")
    max_height: u32 = 0,
    @also_called // #error(S025): '@also_called' takes the names other libraries give this
    rows: u32 = 0,
};

// 枚举的成员、联合的变体也能写
const Shade = union(enum) { black, @also_called("bright_black", "grey") gray, index: u8 };
const Order = enum { first, @also_called("tail", "end") last };

// 常量也能写：图标改过名字
const Icons = struct {
    @also_called("circle_alert", "alert_circle")
    pub const circle_mark = 1;
};

pub fn main() void {
    _ = Icons.circle_alert; // #error(S012): Icons has no member 'circle_alert'; did you mean 'circle_mark'?
    const s: Shade = .bright_black; // #error(S012): Shade has no variant 'bright_black'; did you mean 'gray'?
    const o: Order = .tail; // #error(S012): Order has no member 'tail'; did you mean 'last'?
    _ = .{ s, o };
    const t = Table{ .on_row_click = null }; // #error(S012): Table has no field 'on_row_click'; did you mean 'on_activate'?
    var u = Table{};
    u.height = 3; // #error(S012): Table has no field 'height'; did you mean 'max_height'?
    _ = t;
    _ = u;
}

extern fn getenv(name: [*:0]const u8) [*:0]const u8;

pub fn show() void {
    io.println($"{getenv("PATH")}"); // #error(S002): it's C's text, which has no length; 'c.span(p)' finds the end (import std.core.c)
}
