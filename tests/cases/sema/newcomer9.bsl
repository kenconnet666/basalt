// 照新手写法写小程序撞到的：锁的守卫照别的语言写 unlock；从文件夹里 import 它自己的那个文件
import std.thread.{sync};
import std.thread.{thread}; // #error(S012): module 'std.thread' has no 'thread': the names in the file 'thread.bsl' belong to 'std.thread' itself: 'import std.thread;', then 'thread.…'

pub fn main() void {
    var m: sync.Mutex = .{};
    var held = m.lock();
    defer held.unlock(); // #error(S012): Mutex.Guard has no method 'unlock'; did you mean 'deinit'?
}
