// #cpu_supports 的名字编译期查（clang 的 __builtin_cpu_supports 认的那些）、要编译期就知道；#black_box 要有类型的值；初等函数收浮点
// #only: x86_64
fn pick(name: []const u8) bool {
    return #cpu_supports(name); // #error(S019): known at compile time
}

pub fn main() void {
    _ = #cpu_supports("avx2");
    _ = #cpu_supports("x86-64-v4");
    _ = #cpu_supports("avx9000"); // #error(S002): isn't a CPU feature
    _ = pick("avx2");
    _ = #black_box(3); // #error(S026): needs a typed value
    _ = #black_box(3 as i32);
    const n: i32 = 2;
    _ = #sin(n); // #error(S002): takes a float
    _ = #pow(2.0, 3.0);
}
