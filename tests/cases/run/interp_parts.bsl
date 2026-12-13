// 富文本插值（syntax.md 第 15 节）：收 fmt.Interp 的 inline fn 里 #parts(s) 是插值字符串编译期的段（#Part：文字 .text，
// 洞的 .hole 是 true、.text 是它的源码、.spec 是格式），#hole(s, i) 取第 i 段那个洞的值——库按段排成行内元素（文字一段、组件一段）
// #output: 按 [Ctrl K] 搜索，共 3 项
// #output: parts: 5 | text "按 " | hole "Kbd{ .keys = "Ctrl K" }" | text " 搜索，共 " | hole "n" spec ">2" | text " 项"
// #output: plain: 1 text | runtime: 1 hole basalt
// #output: once: 1 2 calls 2
// #output: pass: <a [b] c>
import std.core.io;
import std.core.fmt;
import std.core.mem;

const Kbd = struct {
    keys: []const u8,
};

// 一行富文本：文字照抄，组件按自己的样子排（这里写成 [键]），别的洞按值写
const Line = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn text(self: *Line, s: []const u8) void {
        mem.copy(self.buf[self.len..][0..s.len], s);
        self.len += s.len;
    }

    fn kbd(self: *Line, k: Kbd) void {
        self.text("[");
        self.text(k.keys);
        self.text("]");
    }

    fn str(self: *const Line) []const u8 {
        return self.buf[0..self.len];
    }
};

inline fn rich(line: *Line, s: fmt.Interp) void {
    inline for (#parts(s), 0..) |p, i| {
        if (!p.hole) {
            line.text(p.text);
        } else if (#TypeOf(#hole(s, i)) == Kbd) { // #TypeOf 只查不算：洞不会多算一次
            line.kbd(#hole(s, i));
        } else {
            var buf: [64]u8 = undefined;
            line.text(fmt.buf_print(&buf, $"{#hole(s, i)}") catch "?");
        }
    }
}

// 段的样子：几段、每段是文字还是洞
inline fn describe(s: fmt.Interp) void {
    io.print($"parts: {#parts(s).len}");
    inline for (#parts(s)) |p| {
        if (p.hole) {
            io.print($" | hole \"{p.text}\"");
            if (p.spec.len != 0) io.print($" spec \"{p.spec}\"");
        } else {
            io.print($" | text \"{p.text}\"");
        }
    }
    io.println("");
}

inline fn kinds(s: fmt.Interp) []const u8 {
    const ps = #parts(s);
    if (ps.len == 1 and ps[0].hole) return "1 hole";
    return if (ps.len == 1) "1 text" else "?";
}

var calls: u32 = 0;

fn next() u32 {
    calls += 1;
    return calls;
}

// 收 fmt.Interp 的 inline fn 原样转交：段照旧是最初那个插值字符串的
inline fn wrap(line: *Line, s: fmt.Interp) void {
    line.text("<");
    rich(line, s);
    line.text(">");
}

pub fn main() void {
    const n: u32 = 3;
    var line = Line{};
    rich(&line, $"按 {Kbd{ .keys = "Ctrl K" }} 搜索，共 {n} 项");
    io.println(line.str());
    describe($"按 {Kbd{ .keys = "Ctrl K" }} 搜索，共 {n:>2} 项");

    var name_buf = [_]u8{ 'b', 'a', 's', 'a', 'l', 't' };
    const name: []const u8 = &name_buf;
    var l2 = Line{};
    rich(&l2, name); // 运行时的字符串是一个洞
    io.println($"plain: {kinds("abc")} | runtime: {kinds(name)} {l2.str()}");

    var l3 = Line{};
    rich(&l3, $"{next()} {next()}"); // 每个洞算一次（#TypeOf 那次不算）
    io.println($"once: {l3.str()} calls {calls}");

    var l4 = Line{};
    wrap(&l4, $"a {Kbd{ .keys = "b" }} c");
    io.println($"pass: {l4.str()}");
}
