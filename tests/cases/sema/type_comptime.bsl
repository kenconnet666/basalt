// 类型里的 comptime { … }：类型（泛型的每个实例）解析完以后编译期跑一次，里面的 #compile_error 跑到才报（泛型实例的附注指到造实例的地方）
pub const Clamp(comptime lo: u32, comptime hi: u32) = struct {
    v: u32 = lo,

    comptime { // 只有 Clamp(9, 1) 报：附注指到造它的那行
        if (lo > hi) #compile_error("Clamp: lo is bigger than hi"); // #error(S029): lo is bigger than hi
    }
};

const Plain = struct {
    x: u32,

    comptime {
        if (#size_of(Plain) != 8) #compile_error("Plain must be 8 bytes"); // #error(S029): Plain must be 8 bytes
    }
};

const Good = Clamp(1, 9);
const Bad = Clamp(9, 1);

const Wrong = struct {
    pub comptime { // #error(P001): takes no 'pub'
    }
};

pub fn main() void {
    _ = Good{};
    _ = Bad{};
    _ = Plain{ .x = 1 };
    _ = Wrong{};
}
