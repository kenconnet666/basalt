// 新手照 React 的直觉写界面会撞到的：循环写在值的位置上、少了 else、数写在要联合的地方、处理函数直接写 lambda、变体的名字记错
import std.io;

/// 间距
const Space = union(enum) { _none, _sm, _md, px: f32, em: f32 };
const Color = union(enum) { _text, _text_muted, _border, _surface, _fill, _accent, _danger, _white, _black, rgb: u32 };
const Tone = enum { accent, neutral, danger };
const Style = struct { gap: Space = ._none, color: Color = ._text, tone: Tone = .accent };
const Handler = struct { call: *const fn () void };
const Button = struct { on_click: ?*const Handler = null, sx: Style = .{} };
const Node = struct { n: i32 = 0 };

const Cx = struct {
    n: i32 = 0,

    pub fn each(c: *Cx, items: []const $T, f: Fn(T) $R) []const Node {
        _ = .{ c, items, f };
        return &.{};
    }
};

fn div(c: *Cx, kids: $C) Node {
    _ = .{ c, kids };
    return .{};
}

fn render(c: *Cx, xs: []const i32) Node {
    return div(c, .{
        for x in xs { div(c, .{x}); }, // #error(S002): a loop isn't a value; make one for each: 'c.each(xs, |x| => …)'
        if (xs.len == 0) div(c, .{}), // #error(S002): 'if' used as a value needs an 'else' (where nothing is fine too: 'else null')
        Button{ .on_click = || => io.println("hi") }, // #error(S002): expected ?*const Handler, found a lambda
    });
}

fn styles() void {
    _ = Style{ .gap = 8 }; // #error(S002): expected Space, found integer literal (say which one it is: '.{ .px = 8 }', '.{ .em = 8 }')
    _ = Style{ .color = ._text_subtle }; // #error(S012): Color has no variant '_text_subtle' (it has _text, _text_muted); did you mean '_text'?
    _ = Style{ .color = ._primary }; // #error(S012): (it has _text, _border, _surface, _fill, _accent, _danger, _white, _black, …)
    _ = Style{ .color = ._acent }; // #error(S012): Color has no variant '_acent'; did you mean '_accent'?
    _ = Style{ .tone = .primary }; // #error(S012): Tone has no member 'primary' (it has accent, neutral, danger)
}

pub fn main() void {
    var c = Cx{};
    _ = render(&c, &.{});
    styles();
}
