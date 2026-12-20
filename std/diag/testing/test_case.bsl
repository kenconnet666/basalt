// 测试和基准共用 BsTest 的布局和过滤规则。只用描述符时不引入测试运行器的导出入口。
import builtin;
import std.core.mem;
import std.core.c;
import std.io.process;

// Windows 的 main 收到的是当前 ANSI 代码页转换后的 argv，非 UTF-8 系统会丢失中文筛选词。
// 测试与基准共用进程库的宽命令行解析。其他平台直接借用调用方传入的参数。
pub const Options = struct {
    wide: ?process.Args = null,
    argv: [*]const [*:0]const u8,
    count: usize,
    index: usize = 1,

    pub fn init(a: mem.Allocator, argc: i32, argv: [*]const [*:0]const u8) !Options {
        if (builtin.os == .windows) {
            const args = try process.args(a);
            return .{ .wide = args, .argv, .count = args.list.len };
        }
        return .{ .argv, .count = #max(0, argc) as usize };
    }

    pub fn deinit(self: *Options, a: mem.Allocator) void {
        if (self.wide) |*args| args.deinit(a);
    }

    pub fn next(self: *Options) ?[]const u8 {
        if (self.index >= self.count) return null;
        const i = self.index;
        self.index += 1;
        if (self.wide) |args| return args.list[i];
        return c.span(self.argv[i]);
    }
};

pub const Test = struct {
    name: [*:0]const u8,
    run: ?*anyopaque,
    file: [*:0]const u8,
    line: i32,
    each: ?*anyopaque, // 表测试：按组跑
    cases: u32,
    fuzz: ?*anyopaque, // 模糊测试块：语料里的每个文件跑一遍
    corpus: ?[*:0]const u8,
    tags: [*:0]const u8, // 逗号分开的标签（@tag）
};

// 名字里含任一个片段才跑（没有片段时全跑）
// --exact：名字片段按整个名字比（wasm 的 basalt test 一个测试起一个进程，按名字单跑）
pub var exact_names: bool = false;

pub fn selected(name: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for f in filters {
        if (if (exact_names) name == f else name.index_of(f) != null) return true;
    }
    return false;
}
