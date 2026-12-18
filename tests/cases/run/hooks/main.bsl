// 钩子（std.md 第 9 节）：包里的 C / C++ 经 basalt_std.h / basalt_std.hpp 用 std 的分配器、锁、线程、任务池。
// #not: wasm32（wasm 上没有 C 编译器、动态库、保证的尾调用）
// 假装的 C++ 库（minilib）只认它自己的钩子，接线文件（wire.cpp）填上 bs_c_malloc / 任务池 / bs::mutex；
// STL 容器、pmr 走 basalt 这边给的数分配的分配器，回来以后数得出分配过、而且都放回了
// #not: musl（musl 的目标没有 C++ 的标准库）
// #output: c 4000
// #output: info: c side done
// #output: lib 332833500
// #output: info(wire): stl 1154
// #output: stl 1154 counted true live 0
// #output: more 1
import std.io;
import std.core.mem;
import std.heap;
import wire;

// 数分配的分配器：包着通用分配器，记次数和还没放回的字节（wire.cpp 只在调它的线程上用）
const Counting = struct {
    allocs: usize = 0,
    live: usize = 0,

    pub fn alloc(self: *Counting, size: usize, align: usize) ?[*]u8 {
        const p = heap.gpa().alloc(size, align);
        if (p == null) return null;
        self.allocs += 1;
        self.live += size;
        return p;
    }

    pub fn resize(self: *Counting, p: [*]u8, old: usize, new: usize, align: usize) bool {
        if (!heap.gpa().resize(p, old, new, align)) return false;
        self.live = self.live - old + new;
        return true;
    }

    pub fn free(self: *Counting, p: [*]u8, size: usize, align: usize) void {
        heap.gpa().free(p, size, align);
        self.live -= size;
    }
};

var counting = Counting{};

// 给 C++ 的：数分配的分配器（生成的 hookpkg.h 里是 bs_Allocator hookpkg_counting(void)）
pub export fn hookpkg_counting() mem.Allocator {
    return &counting as mem.Allocator;
}

pub fn main() void {
    io.println($"c {wire.c_side()}");
    io.println($"lib {wire.wire_library(1000)}");
    const s = wire.wire_stl();
    io.println($"stl {s} counted {counting.allocs > 0} live {counting.live}");
    io.println($"more {wire.c_more()}");
    io.blocking().delete("hooks_io.tmp") catch {};
}
