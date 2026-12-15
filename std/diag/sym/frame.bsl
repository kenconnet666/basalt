// 调用栈里的一帧（符号读取的统一结果：PDB、DWARF 都给这个）

pub const Frame = struct {
    func: []const u8 = "",
    file: []const u8 = "",
    line: u32 = 0, // 0 = 没有行号
    inlined: bool = false, // 这一层是内联进去的函数（它的位置在 file:line，它的调用者在下一帧）
};

// 类型的描述（PDB 的 TPI、DWARF 的类型 DIE 都给这个；调试器按它显示变量的值）
pub const TypeKind = enum { signed, unsigned, float, boolean, pointer, aggregate, array, enumeration, other };
pub const TypeInfo = struct { name: []const u8, size: u32, kind: TypeKind, target: u32 = 0 };
pub const Field = struct { name: []const u8, type_index: u32, offset: u32 };
