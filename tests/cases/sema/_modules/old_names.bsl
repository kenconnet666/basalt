// 标了 @deprecated 的各种声明（deprecated_names.bsl 用）
pub const New = struct { x: i32 = 0, pub fn init() New { return .{}; } };

@deprecated("use New")
pub const Direct = struct { x: i32 = 0, pub fn init() Direct { return .{}; } };

@deprecated("use New")
pub const Old = New;

@deprecated("use make_it")
pub const make = make_it;
pub fn make_it() i32 { return 1; }

@deprecated("use Meters")
pub const Feet = distinct f32;

@deprecated("use Pair")
pub const Two(T: type) = struct { a: T, b: T };

@deprecated("use limit")
pub const max = 5 as i32;
