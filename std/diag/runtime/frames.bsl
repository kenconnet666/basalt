// 运行时共用的符号化结果。与 basalt_rt.h 的 BsFrameInfo 对齐，不引入堆和格式化模块。
pub const FrameInfo = struct {
    func: [256]u8,
    file: [512]u8,
    line: i32,

    pub fn resolve(self: *FrameInfo, pc: usize) void {
        if (#offset_of(FrameInfo, "file") != 256 or #offset_of(FrameInfo, "line") != 768 or #size_of(FrameInfo) != 772) {
            #compile_error("FrameInfo must match BsFrameInfo in basalt_rt.h");
        }
        bs_symbolize(#ptr_from_int(*const anyopaque, pc), self);
    }

    pub fn function(self: *const FrameInfo) []const u8 {
        return terminated(&self.func);
    }

    pub fn path(self: *const FrameInfo) []const u8 {
        return terminated(&self.file);
    }
};

fn terminated(bytes: []const u8) []const u8 {
    for (bytes, 0..) |c, i| {
        if (c == 0) return bytes[0..i];
    }
    return bytes;
}

extern fn bs_symbolize(pc: *const anyopaque, out: *FrameInfo) void;
