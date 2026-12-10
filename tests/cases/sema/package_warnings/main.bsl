// 包的 "warnings"：unused 是 error（S103 照报、算错误），naming 是 off（badName 不报 S107）
pub fn main() void {
    const badName: u32 = 1; // #error(S103): 'badName' is never used
}
