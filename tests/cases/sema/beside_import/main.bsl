// 要的那个模块在 deep 里，旁边的 other.bsl 写着它
pub fn main() void {
    _ = one() + json.parse(); // #error(S001): unknown name 'json': the files next to this one write 'import near.deep.json;'
}
