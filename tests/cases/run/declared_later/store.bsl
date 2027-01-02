import std.core.collections.{SortedMap};

// Cell 写在用它的后面：从别的文件先用到 Store 时它还没解析，表的节点里 [n]Cell 就要问它多大（2027-01-01：编译器崩在这里）
pub const Store = struct { memory: SortedMap(u32, Cell) = .{}, kinds: SortedMap(u8, Kind) = .{} };

pub const Cell = union(enum) { dead, live: []const u8, both: [2]Row };
pub const Row = struct { kind: Kind, n: u32 };
pub const Kind = enum { small, large };
