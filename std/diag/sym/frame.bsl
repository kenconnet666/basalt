// 调用栈里的一帧（符号读取的统一结果：PDB、DWARF 都给这个）

pub const Frame = struct {
    func: []const u8 = "",
    file: []const u8 = "",
    line: u32 = 0, // 0 = 没有行号
    inlined: bool = false, // 这一层是内联进去的函数（它的位置在 file:line，它的调用者在下一帧）
};
