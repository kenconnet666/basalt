// 嵌套回调逐层传入接收者，字段和方法都通过显式参数访问。
// #output: <html><body><div class="a">hi 0</div><p>x</p></body></html>
// #output: depth 0 count 2
// #output: plain 7
import std.io;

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

    pub fn tag(self: *Html, name: []const u8, body: Fn(*Html) void) void {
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

    pub fn body(self: *Html, b: Fn(*Html) void) void {
        self.put("<body>");
        b(self);
        self.put("</body>");
    }

    pub fn div(self: *Html, class: []const u8, b: Fn(*Html) void) void {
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

fn html(h: *Html, b: Fn(*Html) void) void {
    h.put("<html>");
    b(h);
    h.put("</html>");
}

fn with_value(x: i32, b: Fn(i32) void) void {
    b(x);
}

pub fn main() void {
    var page = Html{};
    html(&page, |root| => {
        root.body(|section| => {
            section.div("a", |box| => {
                box.text("hi ");
                box.num(box.depth);
            });
            section.tag("p", |p| => {
                p.text("x");
            });
        });
    });
    io.println(page.buf[0..page.len]);
    io.println($"depth {page.depth} count {page.count}");
    with_value(7, |v| => {
        io.println($"plain {v}");
    });
}
