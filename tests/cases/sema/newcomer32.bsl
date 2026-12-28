// 测试外面的断言（测试里的在 rewrite 的测试里）、接口的方法按值收 self、字面量和一个字节上的方法、Zig 的读整数和交换：说清这里怎么写
import std.core.mem;
import std.core.testing;
import std.core.collections.{List};
import std.io;
import std.io.process;
import std.thread;
import std.http;
import std.core.time;
import std.core.atomic.{Atomic};

const Shape = interface {
    fn area(self: *const Self) f64;
    fn grow(self: *Self, by: f64) void;
};

const Circle = struct {
    r: f64,

    pub fn area(self: Circle) f64 { return self.r * self.r * 3; }
    pub fn grow(self: *Circle, by: f64) void { self.r += by; }
};

const Square = struct {
    w: f64,

    pub fn area(self: *const Square) f32 { return (self.w * self.w) as f32; }
    pub fn grow(self: *Square, by: f64) void { self.w += by; }
};

fn shapes(c: *Circle, s: *Square) void {
    _ = c as Shape; // #error(S027): Circle doesn't satisfy Shape: its 'area' takes a copy of self, and an interface calls it through a pointer: write 'self: *const Circle'
    _ = s as Shape; // #error(S027): Square doesn't satisfy Shape: its 'area' is fn (*const Square) f32, the interface has fn (*const Square) f64
}

fn checked(n: i32) void {
    assert_eq(n, 3); // #error(S001): there's no assert; write 'if (n != 3) #panic("expected n == 3")'
}

fn numbers(xs: []const u8, c: u8, a: mem.Allocator) usize {
    thread.sleep(5.ms); // #error(S012): a length of time is made with '.from_ms(5)'
    const n = 10.min(xs.len); // #error(S012): a literal has no type yet, so no methods either: write '#min(10, xs.len)'
    if (c.is_alphanumeric()) return n; // #error(S012): write 'ascii.is_alnum(c)' (import std.core.text.ascii)
    const id = mem.readInt(u32, xs[4..8], .little); // #error(S012): it's written 'mem.int_at(u32, xs, 4, .little)'
    var p: usize = 1;
    var q: usize = 2;
    mem.swap(usize, &p, &q); // #error(S012): it's written '.{ p, q } = .{ q, p }'
    const ys = xs.to_list(); // #error(S012): it's a slice already
    _ = .{ id, ys, a };
    return p;
}

fn run(a: mem.Allocator, argv: []const []const u8) !void {
    var out = try process.run(io.blocking(), a, argv); // #error(S002): it's made of its fields: '.{ .argv = argv }'
    defer out.deinit(a);
}

fn bytes(a: mem.Allocator, x: testing.Allocator) void { // #error(S012): the type is 'mem.Allocator'
    var out = List(u8).init(a);
    out.write_int(u16, 1, .little); // #error(S012): did you mean 'append_int'?
    _ = x;
}

fn picks(xs: []const Circle) void {
    const same: Fn(Circle) bool = |x| => x.r = 3; // #error(S002): this lambda is to give bool, and an assignment gives nothing: to compare write '=='
    for x in xs { _ = same(x); }
}

fn served(req: *http.Request, res: *http.Response) !void {
    const id = req.params.get("id"); // #error(S012): here it's written 'if (req.matches(.get, "/todos/:id")) |p| … p["id"]'
    try res.json(3); // #error(S012): here it's written 'req.respond_json(200, v)' (answering) or 'res.read_json(T, a, limit)' (reading what came back)
    try res.send("ok"); // #error(S012): here it's written 'req.respond_text(200, s)'
    _ = id;
}

fn counted(n: *Atomic(usize), line: []const u8) !f32 {
    thread.sleep(time.ms(5)); // #error(S012): a length of time is made with 'time.Duration.from_ms(10)'
    _ = n.fetch_add(1); // #error(S010): 'order' is one of .relaxed, .acquire, .release, .acq_rel, .seq_cst
    const at = line.find('='); // #error(S002): one character is looked for with 's.index_of_byte(c)'
    _ = at;
    return line.to_f32(); // #error(S012): write '(try fmt.parse_float(f32, line))' (import std.core.fmt)
}
