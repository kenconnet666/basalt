// 带接收者的尾随块（syntax.md 第 13.1 节）：inline fn 的参数写 Fn(self: *T) void，块里不写 |x|，找不到的名字按 T 的字段、方法找；
// 块里自己的局部优先；嵌套的块只看最里层的接收者；块里能写 self；写了 |x| 的照旧是普通的块参数
// #output: <html><body><div class="a">hi 0</div><p>x</p></body></html>
// #output: depth 0 count 2
// #output: plain 7
import std.core.io;

const Html = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,
    depth: u32 = 0,
    count: u32 = 0,

    fn put(self: *Html, s: []const u8) void {
        for (s) |ch| {
            self.buf[self.len] = ch;
            self.len += 1;
        }
    }

    pub inline fn tag(self: *Html, name: []const u8, body: Fn(self: *Html) void) void {
        self.put("<");
        self.put(name);
        self.put(">");
        self.depth += 1;
        body(self);
        self.depth -= 1;
        self.put("</");
        self.put(name);
        self.put(">");
    }

    pub inline fn body(self: *Html, b: Fn(self: *Html) void) void {
        self.put("<body>");
        b(self);
        self.put("</body>");
    }

    pub inline fn div(self: *Html, class: []const u8, b: Fn(self: *Html) void) void {
        self.put("<div class=\"");
        self.put(class);
        self.put("\">");
        b(self);
        self.put("</div>");
    }

    pub fn text(self: *Html, s: []const u8) void {
        self.put(s);
        self.count += 1;
    }

    pub fn num(self: *Html, n: u32) void {
        const d = [_]u8{'0' + #trunc(u8, n)};
        self.put(d[0..]);
    }
};

inline fn html(h: *Html, b: Fn(self: *Html) void) void {
    h.put("<html>");
    b(h);
    h.put("</html>");
}

inline fn with_value(x: i32, b: Fn(i32) void) void {
    b(x);
}

pub fn main() void {
    var page = Html{};
    html(&page) {
        body() {
            div("a") {
                text("hi ");
                const depth_here = depth; // 字段：self.depth
                num(depth_here);
            }
            tag("p") {
                self.text("x"); // 写全也行
            }
        }
    }
    io.println(page.buf[0..page.len]);
    io.println($"depth {page.depth} count {page.count}");
    with_value(7) |v| {
        io.println($"plain {v}");
    }
}
