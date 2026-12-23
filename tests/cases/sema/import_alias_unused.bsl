// 起了别名又没用到的导入：提醒里说的是别名
import ._modules.lib.{Point as P, limit as cap}; // #error(S102): 'cap' is imported but never used

pub fn main() void {
    const p = P{ .x = 1 };
    _ = p;
}
