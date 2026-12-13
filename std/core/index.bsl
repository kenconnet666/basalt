// 标准库的根：别的包只看得见这里导出的（docs/build.md 第 1、2 节）。import std.core.io 的 io 就是这里转出的模块。
// 文件按用途放在文件夹里（concurrent/ 并发、diag/ 日志和测试、collections/、text/、fmt/、math/ 数和时间……），转出的名字是最后一段：
// 别的包照旧写 import std.core.thread；std 自己里面按文件找，写 import std.core.concurrent.thread

pub import .io;
pub import .fmt;
pub import .collections.sort;
pub import .collections.slice;
pub import .mem;
pub import .collections;
pub import .collections.{List, HashMap, Set, ArrayHashMap, Deque, PriorityQueue, BitSet, SmallList, SlotMap, SoA};
pub import .hash;
pub import .diag.testing;
pub import .diag.test_tags;
pub import .fmt.schema;
pub import .fmt.json;
pub import .math.time;
pub import .math;
pub import .math.decimal;
pub import .math.fixed;
pub import .math.simd;
pub import .math.num;
pub import .diag.log;
pub import .c;
pub import .text;
pub import .text.str;
pub import .text.regex;
pub import .text.base64;
pub import .concurrent.atomic;
pub import .concurrent.thread;
pub import .concurrent.sync;
pub import .concurrent.tasks;
pub import .concurrent.co;
pub import .collections.seq;
pub import .collections.fsm;
pub import .collections.ecs;
pub import .collections.ui_state;
pub import .diag.prof;
