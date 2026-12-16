//*
SVG 的矢量图形 → 移动 / 直线 / 三次曲线 / 闭合的命令（移植自 C++ 引擎的 src/core/data/svg_path.{h,cpp}；界面的矢量图标、路径用）。
路径数据（d）认全部命令：M L H V C S Q T A Z 及小写（相对）；二次曲线升成三次，圆弧按 SVG 1.1 规范 F.6.5 / F.6.6 换成圆心参数，
再切成不超过 90° 的三次曲线。元素认 path / circle / ellipse / rect（带圆角）/ line / polyline / polygon（lucide 图标用到的全部）。
只取几何，不管样式和变换。

    var cmds: List(Cmd) = .{};
    // 用完后调用 cmds.deinit(a)，提前返回也要释放。
    var where: Problem = .{};
    svg_path.parse_path(a, "M2 12a10 10 0 0 1 20 0", &cmds, &where) catch |e| …   // 出错的位置在 where.at

和 C++ 不同的（自己定的）：出错是错误加上位置（Problem），不拼消息字符串（要消息的调用方自己拼，同 std 的 json.parse_diag）。
*//

import std.core.mem;
import std.core.math;
import std.core.fmt;
import std.core.{List};
import engine.core.math.{Vec2d};

pub const Op = enum(u8) { move, line, cubic, close };

@derive(.eq)
pub const Cmd = struct {
    op: Op = .move,
    p: [3]Vec2d = .{ Vec2d{}, Vec2d{}, Vec2d{} }, // move / line：p[0]；cubic：两个控制点和终点
};

pub const Error = error{ bad_path, odd_points, out_of_memory }; // 同 std 的规矩：自己的错误加上 out_of_memory 写在一起

// 出错的地方：路径数据（或者 points 属性）里的字节位置
pub const Problem = struct {
    at: usize = 0,
};

const kappa: f64 = 0.5522847498; // 四分之一圆的三次曲线控制点比例

fn is_space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0C;
}

fn is_digit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn is_alpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn move(p: Vec2d) Cmd {
    return .{ .op = .move, .p = .{ p, Vec2d{}, Vec2d{} } };
}

fn line(p: Vec2d) Cmd {
    return .{ .op = .line, .p = .{ p, Vec2d{}, Vec2d{} } };
}

fn cubic(a: Vec2d, b: Vec2d, c: Vec2d) Cmd {
    return .{ .op = .cubic, .p = .{ a, b, c } };
}

fn close() Cmd {
    return .{ .op = .close };
}

fn v2(x: f64, y: f64) Vec2d {
    return .{ .x, .y };
}

// 路径数据的记号：命令字母和数字（数字之间可以没有分隔：.5.5、1-2；圆弧的标志位可以连写 011）
const Tokens = struct {
    s: []const u8,
    i: usize = 0,

    fn skip(self: *Tokens) void {
        while (self.i < self.s.len and (is_space(self.s[self.i]) or self.s[self.i] == ',')) self.i += 1;
    }

    fn done(self: *Tokens) bool {
        self.skip();
        return self.i >= self.s.len;
    }

    fn command(self: *Tokens) ?u8 {
        self.skip();
        if (self.i < self.s.len and is_alpha(self.s[self.i]) and self.s[self.i] != 'e' and self.s[self.i] != 'E') {
            self.i += 1;
            return self.s[self.i - 1];
        }
        return null;
    }

    fn number(self: *Tokens) ?f64 {
        self.skip();
        const s = self.s;
        const start = self.i;
        if (self.i < s.len and (s[self.i] == '-' or s[self.i] == '+')) self.i += 1;
        var dot = false;
        var digits = false;
        while (self.i < s.len) : (self.i += 1) {
            const c = s[self.i];
            if (is_digit(c)) {
                digits = true;
            } else if (c == '.' and !dot) {
                dot = true;
            } else if ((c == 'e' or c == 'E') and digits) {
                self.i += 1;
                if (self.i < s.len and (s[self.i] == '-' or s[self.i] == '+')) self.i += 1;
                while (self.i < s.len and is_digit(s[self.i])) self.i += 1;
                break;
            } else {
                break;
            }
        }
        if (!digits) {
            self.i = start;
            return null;
        }
        const from = start + (if (s[start] == '+') 1 else 0); // parse_f64 不认开头的 +
        return fmt.parse_f64(s[from..self.i]) catch return null;
    }

    // 圆弧的标志位：一个字符 0 或 1
    fn flag(self: *Tokens) ?bool {
        self.skip();
        if (self.i < self.s.len and (self.s[self.i] == '0' or self.s[self.i] == '1')) {
            self.i += 1;
            return self.s[self.i - 1] == '1';
        }
        return null;
    }

    // 一对坐标，加上 base（相对命令是当前点）
    fn point(self: *Tokens, base: Vec2d) ?Vec2d {
        const x = self.number() orelse return null;
        const y = self.number() orelse return null;
        return v2(base.x + x, base.y + y);
    }
};

// SVG 圆弧（端点参数）→ 三次曲线（SVG 1.1 附录 F.6.5 / F.6.6）
fn arc(a: mem.Allocator, out: *List(Cmd), p0: Vec2d, rx_in: f64, ry_in: f64, rot_deg: f64, large: bool, sweep: bool, p1: Vec2d) mem.Error!void {
    var rx = #abs(rx_in);
    var ry = #abs(ry_in);
    if (rx == 0 or ry == 0 or p0 == p1) return out.push(a, line(p1));
    const phi = rot_deg * math.pi / 180;
    const cp = #cos(phi);
    const sp = #sin(phi);
    const dx = (p0.x - p1.x) / 2;
    const dy = (p0.y - p1.y) / 2;
    const x1 = cp * dx + sp * dy;
    const y1 = -sp * dx + cp * dy;
    // 半径太小时等比放大（F.6.6）
    const lambda = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry);
    if (lambda > 1) {
        rx *= #sqrt(lambda);
        ry *= #sqrt(lambda);
    }
    const num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
    const den = rx * rx * y1 * y1 + ry * ry * x1 * x1;
    var coef = #sqrt(#max(0.0, num / den));
    if (large == sweep) coef = -coef;
    const cxp = coef * rx * y1 / ry;
    const cyp = -coef * ry * x1 / rx;
    const cx = cp * cxp - sp * cyp + (p0.x + p1.x) / 2;
    const cy = sp * cxp + cp * cyp + (p0.y + p1.y) / 2;
    const theta1 = angle(1, 0, (x1 - cxp) / rx, (y1 - cyp) / ry);
    var dtheta = angle((x1 - cxp) / rx, (y1 - cyp) / ry, (-x1 - cxp) / rx, (-y1 - cyp) / ry);
    if (!sweep and dtheta > 0) dtheta -= 2 * math.pi;
    if (sweep and dtheta < 0) dtheta += 2 * math.pi;
    const n = #max(1.0, #ceil(#abs(dtheta) / (math.pi / 2) - 1e-9)) as u32;
    const step = dtheta / (n as f64);
    const k = 4.0 / 3.0 * #tan(step / 4);
    const e = Ellipse{ .cx, .cy, .rx, .ry, .cp, .sp };
    var t0 = theta1;
    for i in [0..n) {
        const last = i + 1 == n;
        const t1 = if (last) theta1 + dtheta else t0 + step;
        const a0 = e.point_at(t0);
        const a1 = if (last) p1 else e.point_at(t1);
        out.push(a, cubic(a0 + e.deriv_at(t0) * k, a1 - e.deriv_at(t1) * k, a1)) catch |err| return err;
        t0 = t1;
    }
}

fn angle(ux: f64, uy: f64, vx: f64, vy: f64) f64 {
    return #atan2(ux * vy - uy * vx, ux * vx + uy * vy);
}

// 转过 phi 的椭圆上参数 t 处的点、切向量
const Ellipse = struct {
    cx: f64,
    cy: f64,
    rx: f64,
    ry: f64,
    cp: f64,
    sp: f64,

    fn point_at(self: Ellipse, t: f64) Vec2d {
        const x = self.rx * #cos(t);
        const y = self.ry * #sin(t);
        return v2(self.cx + self.cp * x - self.sp * y, self.cy + self.sp * x + self.cp * y);
    }

    fn deriv_at(self: Ellipse, t: f64) Vec2d {
        const x = -self.rx * #sin(t);
        const y = self.ry * #cos(t);
        return v2(self.cp * x - self.sp * y, self.sp * x + self.cp * y);
    }
};

// 圆 / 椭圆：四段三次曲线，从最右边的点顺时针（y 向下）
fn ellipse(a: mem.Allocator, out: *List(Cmd), cx: f64, cy: f64, rx: f64, ry: f64) mem.Error!void {
    const kx = rx * kappa;
    const ky = ry * kappa;
    out.push(a, move(v2(cx + rx, cy))) catch |err| return err;
    out.push(a, cubic(v2(cx + rx, cy + ky), v2(cx + kx, cy + ry), v2(cx, cy + ry))) catch |err| return err;
    out.push(a, cubic(v2(cx - kx, cy + ry), v2(cx - rx, cy + ky), v2(cx - rx, cy))) catch |err| return err;
    out.push(a, cubic(v2(cx - rx, cy - ky), v2(cx - kx, cy - ry), v2(cx, cy - ry))) catch |err| return err;
    out.push(a, cubic(v2(cx + kx, cy - ry), v2(cx + rx, cy - ky), v2(cx + rx, cy))) catch |err| return err;
    out.push(a, close()) catch |err| return err;
}

// 元素里属性的值（前面是空白、后面紧跟 ="）
fn attr(el: []const u8, name: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (at + name.len <= el.len) : (at += 1) {
        if (el[at .. at + name.len] != name) continue;
        const i = at + name.len;
        if (at == 0 or !is_space(el[at - 1])) continue;
        if (i + 1 >= el.len or el[i] != '=' or el[i + 1] != '"') continue;
        const end = el[i + 2 ..].index_of_byte('"') orelse return null;
        return el[i + 2 .. i + 2 + end];
    }
    return null;
}

fn number_attr(el: []const u8, name: []const u8) ?f64 {
    var t = Tokens{ .s = attr(el, name) orelse return null };
    return t.number();
}

// 矩形（可带圆角 rx / ry；只写一个时另一个取同值，同 SVG）
fn rect(a: mem.Allocator, out: *List(Cmd), el: []const u8) mem.Error!void {
    const x = number_attr(el, "x") orelse 0;
    const y = number_attr(el, "y") orelse 0;
    const w = number_attr(el, "width") orelse 0;
    const h = number_attr(el, "height") orelse 0;
    const rx_attr = number_attr(el, "rx");
    const ry_attr = number_attr(el, "ry");
    var rx = rx_attr orelse (ry_attr orelse 0);
    var ry = ry_attr orelse rx;
    rx = #min(rx, w / 2);
    ry = #min(ry, h / 2);
    if (rx == 0 or ry == 0) {
        const square = [_]Cmd{ move(v2(x, y)), line(v2(x + w, y)), line(v2(x + w, y + h)), line(v2(x, y + h)), close() };
        out.append_slice(a, square[0..]) catch |err| return err;
        return;
    }
    const kx = rx * kappa;
    const ky = ry * kappa;
    out.push(a, move(v2(x + rx, y))) catch |err| return err;
    out.push(a, line(v2(x + w - rx, y))) catch |err| return err;
    out.push(a, cubic(v2(x + w - rx + kx, y), v2(x + w, y + ry - ky), v2(x + w, y + ry))) catch |err| return err;
    out.push(a, line(v2(x + w, y + h - ry))) catch |err| return err;
    out.push(a, cubic(v2(x + w, y + h - ry + ky), v2(x + w - rx + kx, y + h), v2(x + w - rx, y + h))) catch |err| return err;
    out.push(a, line(v2(x + rx, y + h))) catch |err| return err;
    out.push(a, cubic(v2(x + rx - kx, y + h), v2(x, y + h - ry + ky), v2(x, y + h - ry))) catch |err| return err;
    out.push(a, line(v2(x, y + ry))) catch |err| return err;
    out.push(a, cubic(v2(x, y + ry - ky), v2(x + rx - kx, y), v2(x + rx, y))) catch |err| return err;
    out.push(a, close()) catch |err| return err;
}

// 路径数据（path 的 d 属性）追加到 out；写错时是 error.bad_path，出错的位置写进 problem
pub fn parse_path(a: mem.Allocator, d: []const u8, out: *List(Cmd), problem: ?*Problem) Error!void {
    var t = Tokens{ .s = d };
    var cur = Vec2d{};
    var start = Vec2d{};
    var last_ctrl: ?Vec2d = null; // 上一条曲线的第二个控制点（S / T 的反射用）
    var last_quad: ?Vec2d = null;
    var cmd: u8 = 0;
    while (true) {
        if (t.command()) |c| {
            cmd = c;
        } else {
            if (t.done()) break;
            if (cmd == 0) return bad(problem, t.i);
            // 省略命令字母：重复上一个（M 之后的坐标当 L）
            if (cmd == 'M') cmd = 'L';
            if (cmd == 'm') cmd = 'l';
        }
        const rel = cmd >= 'a' and cmd <= 'z';
        const base = if (rel) cur else Vec2d{};
        var ctrl: ?Vec2d = null;
        var quad: ?Vec2d = null;
        switch (cmd & ~(0x20 as u8)) {
            'M' => {
                const p = t.point(base) orelse return bad(problem, t.i);
                cur = p;
                start = p;
                out.push(a, move(cur)) catch |err| return err;
            },
            'L' => {
                cur = t.point(base) orelse return bad(problem, t.i);
                out.push(a, line(cur)) catch |err| return err;
            },
            'H', 'V' => {
                const v = t.number() orelse return bad(problem, t.i);
                const axis = if (cmd & ~(0x20 as u8) == 'H') &cur.x else &cur.y;
                axis.* = if (rel) axis.* + v else v;
                out.push(a, line(cur)) catch |err| return err;
            },
            'C' => {
                const c1 = t.point(base) orelse return bad(problem, t.i);
                const c2 = t.point(base) orelse return bad(problem, t.i);
                const p = t.point(base) orelse return bad(problem, t.i);
                out.push(a, cubic(c1, c2, p)) catch |err| return err;
                ctrl = c2;
                cur = p;
            },
            'S' => {
                const c1 = if (last_ctrl) |lc| cur * 2.0 - lc else cur;
                const c2 = t.point(base) orelse return bad(problem, t.i);
                const p = t.point(base) orelse return bad(problem, t.i);
                out.push(a, cubic(c1, c2, p)) catch |err| return err;
                ctrl = c2;
                cur = p;
            },
            'Q', 'T' => {
                const q = if (cmd & ~(0x20 as u8) == 'Q') (t.point(base) orelse return bad(problem, t.i)) else if (last_quad) |lq| cur * 2.0 - lq else cur;
                const p = t.point(base) orelse return bad(problem, t.i);
                // 二次升三次：控制点各取 2/3
                out.push(a, cubic(cur + (q - cur) * (2.0 / 3.0), p + (q - p) * (2.0 / 3.0), p)) catch |err| return err;
                quad = q;
                cur = p;
            },
            'A' => {
                const rx = t.number() orelse return bad(problem, t.i);
                const ry = t.number() orelse return bad(problem, t.i);
                const rot = t.number() orelse return bad(problem, t.i);
                const large = t.flag() orelse return bad(problem, t.i);
                const sweep = t.flag() orelse return bad(problem, t.i);
                const p = t.point(base) orelse return bad(problem, t.i);
                arc(a, out, cur, rx, ry, rot, large, sweep, p) catch |err| return err;
                cur = p;
            },
            'Z' => {
                out.push(a, close()) catch |err| return err;
                cur = start;
            },
            else => return bad(problem, t.i),
        }
        last_ctrl = ctrl;
        last_quad = quad;
    }
}

fn bad(problem: ?*Problem, at: usize) Error!void {
    if (problem) |p| p.at = at;
    return error.bad_path;
}

// 一个 SVG 文档里全部图形元素的几何，按文档顺序追加到 out
pub fn parse_shapes(a: mem.Allocator, svg: []const u8, out: *List(Cmd), problem: ?*Problem) Error!void {
    var i: usize = 0;
    while (true) {
        const lt = i + (svg[i..].index_of_byte('<') orelse break);
        const gt = lt + (svg[lt..].index_of_byte('>') orelse break);
        i = gt + 1;
        const el = svg[lt + 1 .. gt];
        var tag_end: usize = 0;
        while (tag_end < el.len and (is_alpha(el[tag_end]) or is_digit(el[tag_end]))) tag_end += 1;
        const tag = el[0..tag_end];
        if (tag == "path") {
            if (attr(el, "d")) |d| (parse_path(a, d, out, problem) catch |err| return err);
        } else if (tag == "circle") {
            const r = number_attr(el, "r") orelse 0;
            ellipse(a, out, number_attr(el, "cx") orelse 0, number_attr(el, "cy") orelse 0, r, r) catch |err| return err;
        } else if (tag == "ellipse") {
            ellipse(a, out, number_attr(el, "cx") orelse 0, number_attr(el, "cy") orelse 0, number_attr(el, "rx") orelse 0, number_attr(el, "ry") orelse 0) catch |err| return err;
        } else if (tag == "line") {
            out.push(a, move(v2(number_attr(el, "x1") orelse 0, number_attr(el, "y1") orelse 0))) catch |err| return err;
            out.push(a, line(v2(number_attr(el, "x2") orelse 0, number_attr(el, "y2") orelse 0))) catch |err| return err;
        } else if (tag == "polyline" or tag == "polygon") {
            const points = attr(el, "points") orelse continue;
            var t = Tokens{ .s = points };
            var first = true;
            while (t.number()) |x| {
                const y = t.number() orelse {
                    if (problem) |p| p.at = t.i;
                    return error.odd_points;
                };
                out.push(a, if (first) move(v2(x, y)) else line(v2(x, y))) catch |err| return err;
                first = false;
            }
            if (tag == "polygon") (out.push(a, close()) catch |err| return err);
        } else if (tag == "rect") {
            rect(a, out, el) catch |err| return err;
        }
    }
}
