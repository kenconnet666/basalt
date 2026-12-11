// 标准库的根：别的包只看得见这里导出的（docs/build.md 第 1、2 节）。import std.core.io 的 io 就是这里转出的模块。

pub import .io;
pub import .fmt;
pub import .sort;
pub import .mem;
pub import .collections;
pub import .collections.{List, HashMap, Set, ArrayHashMap, Deque, PriorityQueue, BitSet, SmallList, SlotMap};
pub import .hash;
pub import .testing;
pub import .schema;
pub import .json;
pub import .time;
pub import .log;
pub import .c;
pub import .text;
pub import .regex;
pub import .atomic;
pub import .thread;
pub import .sync;
pub import .tasks;
pub import .co;
pub import .seq;
pub import .prof;
