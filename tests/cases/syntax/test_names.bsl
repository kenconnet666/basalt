// 测试的名字没加引号（Zig 里拿声明的名字当测试的名字）、没写名字：说清楚，后面的照查
import std.core.testing;

fn double(n: u32) u32 { return n * 2; }

test double { // #error(P001): a test's name is a string, in quotes
    try #expect(double(2) == 4);
}

fuzz double |n: u16| { // #error(P001): a test's name is a string, in quotes
    try #expect(double(n) == n as u32 + n);
}

test { // #error(P001): a test has a name, what it checks
    try #expect(double(0) == 0);
}

pub fn main() void { _ = double(1); }
