//*
错误跨线程时的来路。每个线程各记各的：经过哪几处、说的是什么（打不开的那个文件）——结果是错误的话，干活的那个线程把它打包（pack），
等结果的线程接上再往后记（adopt），打出来就是连着的一条：

    error.not_found: 'posts/b.md'
      load.bsl:12  read_post        ← 在那个线程上
      main.bsl:30  main             ← try t.join()

Thread.join、tasks 和 io 的 Future.wait、任务组、try_parallel_map 都用它。没出错时什么都不做。
*//
import std.heap;
import std.core.mem;

extern fn bs_trail_size() usize; // 打包好的有多大；0 是这个运行时不记（网页、单片机）
extern fn bs_trail_pack(out: *anyopaque) void;
extern fn bs_trail_adopt(from: *const anyopaque) void;

pub const Trail = struct {
    box: []u64 = &.{},

    /// r 是错误：这个线程上刚记的那条路打包
    pub fn pack(r: *const $R) Trail {
        if (comptime #type_kind(R) == .error_union) {
            if (r.*) |_| return .{} else |_| {}
            const n = bs_trail_size().div_ceil(8);
            if (n == 0) return .{};
            const box = mem.try_alloc(heap.gpa(), u64, n) catch return .{}; // 内存都没了：错误照交，只是没有来路
            bs_trail_pack(box.ptr);
            return .{ .box };
        } else {
            return .{};
        }
    }

    /// 接到这个线程上：下面交出去的错误就是它
    pub fn adopt(self: *const Trail) void {
        if (self.box.len != 0) bs_trail_adopt(self.box.ptr);
    }

    pub fn deinit(self: *Trail) void {
        if (self.box.len != 0) mem.free(heap.gpa(), self.box);
        self.box = &.{};
    }
};
