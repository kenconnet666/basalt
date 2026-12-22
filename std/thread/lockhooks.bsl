//*
锁的钩子：自己写的锁（std.core.sync 的、io 的协程锁）加锁前后、放锁前后各调一次——
--sanitize=thread 时给 ThreadSanitizer 的注解（compiler-rt 的 tsan_interface.h：不然它看不懂按 futex / 自旋写的锁，报假的数据竞争），
--profile 时报给 Tracy（std.core.prof：谁在等、拿着多久，名字是锁的类型，有 read 方法的是读写锁）；
两样都不开时条件编译期就知道，什么都不生成。别的自己写的锁也照这样调：

    lockhooks.pre_lock(self, 0);              // 等之前（try 的带 lockhooks.try_lock）
    …拿到…
    lockhooks.post_lock(self, 0);             // 没拿到的 try 带 lockhooks.try_lock | lockhooks.try_failed
    lockhooks.pre_unlock(self, 0);
    …放掉…
    lockhooks.post_unlock(self, 0);           // 读锁都带 lockhooks.read
*//

import builtin;
import std.core.prof;

pub const read: u32 = 1 << 3; // __tsan_mutex_read_lock
pub const try_lock: u32 = 1 << 4; // __tsan_mutex_try_lock
pub const try_failed: u32 = 1 << 5; // __tsan_mutex_try_lock_failed

pub fn pre_lock(l: *$L, flags: u32) void {
    if (builtin.sanitize == .thread) __tsan_mutex_pre_lock(l, flags);
    if (builtin.profile and flags & try_lock == 0)
        prof.lock_wait(l, #type_name(L), #has_method(L, "read"), flags & read != 0);
}

pub fn post_lock(l: *$L, flags: u32) void {
    if (builtin.sanitize == .thread) __tsan_mutex_post_lock(l, flags, 0);
    if (builtin.profile) {
        if (flags & try_lock != 0) {
            prof.lock_tried(l, #type_name(L), #has_method(L, "read"), flags & read != 0, flags & try_failed == 0);
        } else {
            prof.lock_got(l, #type_name(L), #has_method(L, "read"), flags & read != 0);
        }
    }
}

pub fn pre_unlock(l: *$L, flags: u32) void {
    if (builtin.sanitize == .thread) _ = __tsan_mutex_pre_unlock(l, flags);
    if (builtin.profile) prof.lock_release(l, #type_name(L), #has_method(L, "read"), flags & read != 0);
}

pub fn post_unlock(l: *$L, flags: u32) void {
    if (builtin.sanitize == .thread) __tsan_mutex_post_unlock(l, flags);
}

extern fn __tsan_mutex_pre_lock(addr: *anyopaque, flags: u32) void;
extern fn __tsan_mutex_post_lock(addr: *anyopaque, flags: u32, recursion: i32) void;
extern fn __tsan_mutex_pre_unlock(addr: *anyopaque, flags: u32) i32;
extern fn __tsan_mutex_post_unlock(addr: *anyopaque, flags: u32) void;
