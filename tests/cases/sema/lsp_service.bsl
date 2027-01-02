// 语言服务的方法名写错、给的东西不对：编的时候就说（2027-01-01）
import std.lsp;

const Typo = struct {
    pub fn hover(self: *Typo, doc: lsp.Snapshot) ?[]const u8 { _ = self; return doc.uri; }
    pub fn hovers(self: *Typo, doc: lsp.Snapshot) ?[]const u8 { _ = self; return doc.uri; }
};
const Wrong = struct {
    pub fn definition(self: *Wrong, at: usize) usize { _ = self; return at; }
};
const Nothing = struct { x: u32 = 0 };

pub fn main() void {
    var a = Typo{};
    var b = Wrong{};
    var c = Nothing{};
    var x = lsp.Service(Typo){ .of = &a };
    var y = lsp.Service(Wrong){ .of = &b };
    var z = lsp.Service(Nothing){ .of = &c };
    _ = &x as lsp.Handler; // #error(S029): no request is called 'hovers'
    _ = &y as lsp.Handler; // #error(S029): 'definition' gives usize
    _ = &z as lsp.Handler; // #error(S029): Nothing handles nothing
}
