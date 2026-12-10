//! 固定缓冲（docs/std.md 第 5 节）：在给定的一段内存（常是栈上的数组）里按顺序切，用完了就是 out_of_memory，不向别处要。
//! 单个的 free / resize 只对最后一块起作用（别的什么也不做），reset 全部收回。只给一个线程用。
//!
//!     var buf: [256]u8 = undefined;
//!     var fb = mem.FixedBuffer.init(&buf);
//!     const a = fb.allocator();

pub const FixedBuffer = struct {
    buf: []u8,
    end: usize = 0, // 用到哪

    pub fn init(buf: []u8) FixedBuffer {
        return .{ .buf = buf };
    }

    /// 接口值：借着 self，self 要比用它的东西活得久
    pub fn allocator(self: *FixedBuffer) Allocator {
        return self as Allocator;
    }

    /// 全部收回（之前切出去的都不能再用）
    pub fn reset(self: *FixedBuffer) void {
        self.end = 0;
    }

    pub fn alloc(self: *FixedBuffer, size: usize, align: usize) ?[*]u8 {
        const base = #int_from_ptr(self.buf.ptr);
        const start = align_forward(base + self.end, align) - base;
        if (start > self.buf.len or self.buf.len - start < size) return null;
        self.end = start + size;
        return self.buf.ptr + start;
    }

    pub fn resize(self: *FixedBuffer, p: [*]u8, old: usize, new: usize, align: usize) bool {
        _ = align;
        if (!self.is_last(p, old)) return new <= old; // 中间的块：变小就当变了（多出来的不收回）
        const start = self.end - old;
        if (self.buf.len - start < new) return false;
        self.end = start + new;
        return true;
    }

    pub fn free(self: *FixedBuffer, p: [*]u8, size: usize, align: usize) void {
        _ = align;
        if (self.is_last(p, size)) self.end -= size;
    }

    fn is_last(self: *const FixedBuffer, p: [*]u8, size: usize) bool {
        return size <= self.end and p == self.buf.ptr + (self.end - size);
    }
};
