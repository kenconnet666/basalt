//! 无栈协程（syntax.md 第 19.1 节，LLVM 的协程 pass）：async fn 的返回类型决定是哪种。第七批先做了生成器：
//!
//!     async fn count(n: u32) co.Gen(u32) {
//!         for (0..n) |i| yield i as u32;
//!     }
//!     for (count(10)) |x| sum += x;          // 生成器直接接 for（不停 next() 到 null，结束时放掉帧）
//!
//! 调用 async fn 不跑它的体：先挂起，第一次 next() 才开始跑到第一个 yield。帧在堆上（LLVM 能证明不逃出调用方时把分配消掉）。
//! 边界：一个生成器只有一个主人（Gen 不要复制以后两边都用、都 deinit）；next() 到 null 以后再 next() 还是 null；
//! 销毁挂起着的生成器（deinit、for 提前 break）会跑它里面已经登记的 defer / scope 的释放。
//! 还没做：co.Task(T) / await、co.Stream(T) / for await、co.all / any、结构化并发和取消（第七批接着做）。

/// 生成器：async fn 返回它、体里 yield 出 T。编译器认的约定（不认名字）：第一个字段是协程的句柄、有 pub const Yield = T
pub const Gen(T: type) = struct {
    handle: *anyopaque,

    pub const Yield = T;

    /// 跑到下一个 yield、给出那个值；体跑完了是 null
    pub fn next(self: *Self) ?T {
        if (#coro_done(self.handle)) return null;
        #coro_resume(self.handle);
        if (#coro_done(self.handle)) return null;
        return #coro_promise(self.handle, T).*;
    }

    /// 放掉帧（挂起着的先跑它登记的 defer）
    pub fn deinit(self: *Self) void {
        #coro_destroy(self.handle);
    }
};
