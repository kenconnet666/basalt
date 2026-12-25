//*
LLVM 的目标登记表（TargetRegistry：进程里的一张链表）谁在登记。登记不是线程安全的：两个线程同时登记同一个目标，它在链表里
就指着自己，以后谁按三元组找目标都转不出来——用户的 CLion 里六个语言服务这样各占着一个核（2026-12-25）。

登记的不只我们：libclang 每次建索引（clang_createIndex）、lld 每次链接都把库里全部的目标登记一遍，用的是同一张表（Windows 上
它们都链着 libLLVM-23.dll）。已经登记过的再登记不动链表，所以：

- 我们载 LLVM 时就把库里全部的目标登记好（llvm/target.bsl 的 register，不只用得到的那几个），拿着 registering；
- libclang 建索引时拿着 registering（cinterop/cimport.bsl）；
- lld、进程内的 clang 都从载好的 LLVM 里取，自然在登记以后。
*//

import std.thread.sync;

pub var registering: sync.Mutex = .{};
