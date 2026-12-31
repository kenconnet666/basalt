// 参数标着 @keeps：交进来的留到这次调用以后，局部变量的地址交给它就提醒（S130）；自己收来的又交给它，自己那个参数也算，传几手都跟得到
import std.core.mem;

const Act = struct { ctx: *anyopaque };

const Cx = struct {
    a: mem.Allocator,

    // 处理函数要用的留到事件来的时候
    fn on(self: *Cx, @keeps s: $S) Act {
        const p = mem.create(self.a, S);
        p.* = s;
        return .{ .ctx = p };
    }
};

const Color = struct { alpha: bool };
const Kind = union(enum) { color: Color, none };

fn swatch(c: *Cx, col: *const Color, label: []const u8) Act {
    return c.on(.{ .col, .label }); // col、label 都留下了
}

fn row(c: *Cx, k: *const Kind) ?Act {
    return switch (k.*) {
        .color => |col| swatch(c, &col, "tint"), // #error(S130): 'swatch' hands it on to 'Cx.on', which keeps it after the call, and this is an address into 'col', gone when 'row' returns: '|col|' is a copy; write '|*col|' and hand over 'col' itself
        .none => null,
    };
}

fn row_right(c: *Cx, k: *const Kind) ?Act {
    return switch (k.*) { .color => |*col| swatch(c, col, "tint"), .none => null };
}

fn counter(c: *Cx) Act {
    var n: u32 = 0;
    n += 1;
    return c.on(&n); // #error(S130): 'Cx.on' keeps what it is given here after the call, and this is an address into 'n', gone when 'counter' returns
}

fn numbered(c: *Cx, n: u32) Act {
    var buf: [8]u8 = undefined;
    buf[0] = '0' + #trunc(u8, n % 10);
    return outer(c, buf[0..1]); // #error(S130): 'outer' hands it on to 'Cx.on'
}
fn outer(c: *Cx, text: []const u8) Act { return swatch(c, &plain, text); } // 传两手
const plain = Color{ .alpha = false };

// 用完就算的不提醒
fn first(xs: []const u8) u8 { return xs[0]; }
fn sum(n: u8) u32 { const xs = [_]u8{ 1, n }; return first(&xs); }

pub fn main() void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var c = Cx{ .a = arena.allocator() };
    const k = Kind{ .color = plain };
    _ = row(&c, &k);
    _ = row_right(&c, &k);
    _ = counter(&c);
    _ = numbered(&c, 3);
    _ = sum(3);
}
