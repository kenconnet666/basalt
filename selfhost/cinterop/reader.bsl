//! 读 C 头文件模块（load.CHeaders 的实现）：libclang 第一次用到时才载（几十 MB，不读 C 头文件的程序不付这个代价），
//! 照 cimport 把头文件翻成 basalt 源码。工具链、sysroot 由驱动的 configure 找（第一次用到时）
import std.core.mem;
import std.core.collections.{List};
import basalt.front.load;
import basalt.platform.target as platform;
import .clang;
import .cimport;

pub const Reader = struct {
    target: platform.Target,
    configure: *fn (*Reader, mem.Allocator) ?[]const u8, // 找工具链（root、clang_exe、flags）；找不到时给原因
    failure: ?[]const u8 = null,
    root: []const u8 = "", // 工具链的目录（libclang 在它下面）
    clang_exe: []const u8 = "",
    triple: []const u8,
    flags: []const []const u8 = &.{}, // 每次读头文件都加的（安卓：--sysroot= NDK 的 sysroot）
    lib: ?clang.Clang = null,
    tried: bool = false,

    pub fn api(self: *Reader, a: mem.Allocator) ?*const clang.Api {
        if (!self.tried) {
            self.tried = true;
            self.failure = self.configure(self, a);
            if (self.failure == null) self.lib = clang.Clang.open(a, self.root);
        }
        if (self.lib) |*l| return &l.api;
        return null;
    }

    pub fn deinit(self: *Reader) void {
        if (self.lib) |*l| l.deinit();
    }

    // 交给装模块的（Program.c_headers）
    pub fn headers(self: *Reader) load.CHeaders {
        return .{ .ctx = self, .translate = translate };
    }
};

fn translate(ctx: *anyopaque, a: mem.Allocator, req: load.CRequest) load.CResult {
    const r = ctx as *Reader;
    const lib_api = r.api(a) ?? return .{ .unavailable = true, .failure = r.failure ?? "reading C headers needs libclang from the toolchain (tools/toolchain/toolchain.ps1 -Sdk on Windows, tools/toolchain/toolchain.sh on Linux)" };
    var flags = List([]const u8).init(a);
    flags.append_slice(r.flags);
    flags.append_slice(req.flags);
    const ci = cimport.import_module(a, lib_api, .{ .clang_exe = r.clang_exe, .triple = r.triple, .headers = req.headers, .flags = flags.items, .strip_prefix = req.strip_prefix });
    return .{ .source = ci.source, .wrappers = ci.wrappers, .flags = flags.to_owned_slice(), .failure = ci.failure };
}
