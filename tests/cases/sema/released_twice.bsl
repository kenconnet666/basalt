// 一样东西放两回（S128）：交给了别人、别人的 deinit 也放它，两条 errdefer 出错时都做
import std.core.mem;
import std.sys.{Library};

const Device = struct {
    a: mem.Allocator,
    lib: Library,
    name: []u8 = &.{},

    fn pick(self: *Device) !void { if (self.name.len == 0) return error.no_gpu; }

    fn deinit(self: *Device) void {
        mem.free(self.a, self.name);
        self.lib.deinit();
    }
};

// 只借着 lib 用：deinit 不放它
const Borrower = struct {
    lib: Library,

    fn start(self: *Borrower) !void { if (self.lib.symbol(*fn () void, "start") == null) return error.missing; }

    fn deinit(self: *Borrower) void { _ = self; }
};

pub fn twice(a: mem.Allocator) !Device {
    var lib = try Library.open("x.dll");
    errdefer lib.deinit();
    var d = Device{ .a, .lib };
    errdefer d.deinit(); // #error(S128): 'lib' is released twice on an error: 'd' holds it now and its 'deinit' releases 'lib', and the one above does too
    try d.pick();
    return d;
}

pub fn freed_twice(a: mem.Allocator, from: Library) !Device {
    const text = mem.dupe(a, u8, "gpu");
    errdefer mem.free(a, text);
    var d: Device = .{ .a, .lib = from, .name = text };
    errdefer { d.deinit(); } // #error(S128): 'text' is released twice on an error: 'd' holds it now and its 'deinit' releases 'name'
    try d.pick();
    return d;
}

pub fn borrowed() !Borrower { // 借着的：各放各的
    var lib = try Library.open("x.dll");
    errdefer lib.deinit();
    var b = Borrower{ .lib };
    errdefer b.deinit();
    try b.start();
    return b;
}

pub fn no_more_errors(a: mem.Allocator) !Device { // 后面不会出错了：两条都不做
    var lib = try Library.open("x.dll");
    errdefer lib.deinit();
    if (lib.symbol(*fn () void, "x") == null) return error.missing;
    var d = Device{ .a, .lib };
    errdefer d.deinit();
    return d;
}

pub fn right(a: mem.Allocator) !Device { // 拿到就交出去，只留一条
    var d = Device{ .a, .lib = try Library.open("x.dll") };
    errdefer d.deinit();
    try d.pick();
    return d;
}
