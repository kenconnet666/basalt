// 标准库的根：别的包只看得见这里导出的（docs/build.md 第 1、2 节）。import std.core.io 的 io 就是这里转出的模块。
// 文件按用途放在文件夹里（collections/、text/、fmt/、math/ 数和时间……），转出的名字是最后一段：
// 别的包写 import std.core.time；std.core 自己里面按文件找，写 import std.core.math.decimal 这样。
// 只放不碰系统的（std.md 第 0.3 节）：线程在 std.thread、打印和文件在 std.io、日志在 std.diag

pub import .io;
pub import .fmt;
pub import .collections.sort;
pub import .collections.slice;
pub import .mem;
pub import .collections;
pub import .collections.{
    List, RawList, HashMap, Set, SortedMap, SortedSet, ArrayHashMap, Deque, PriorityQueue, BitSet, SmallList, SlotMap,
    SoA
};
pub import .hash;
pub import .testing;
pub import .prof;
pub import .types;
pub import .atomic;
pub import .co;
pub import .co.context; // 切栈的底层（有栈协程、测试运行器让测试跑在自己的栈上）
pub import .fmt.schema;
pub import .fmt.json;
pub import .fmt.csv;
pub import .fmt.toml;
pub import .fmt.yaml;
pub import .fmt.xml;
pub import .time;
pub import .bytes;
pub import .math;
pub import .math.decimal;
pub import .math.fixed;
pub import .math.fft;
pub import .math.simd;
pub import .math.num;
pub import .math.random;
pub import .c;
pub import .text;
pub import .text.str;
pub import .text.regex;
pub import .text.base64;
pub import .text.base32;
pub import .text.hex;
pub import .collections.seq;
pub import .collections.fsm;
pub import .collections.ecs;

// 附带详情的业务错误。Code 必须是普通枚举，Details 由接口定义，跨进程的标识由协议显式映射。
pub const Failure(Code: type, Details: type) = struct {
    code: Code,
    details: Details,

    pub fn name(self: *const Self) []const u8 {
        return #tag_name(self.code);
    }
};
