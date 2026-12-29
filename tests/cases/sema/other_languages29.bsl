// C++、Java、C#、Swift、Kotlin 整句不一样的写法（selfhost/syntax/foreign_oo.bsl）：说这里怎么写，后面的照常分析
template <typename T> // #error(P001): type parameters are ordinary parameters: 'fn first(T: type, xs: []const T) T', 'const Box(T: type) = struct { v: T };'
pub const Shape = struct {
public: // #error(P001): there are no 'public:' sections: 'pub' goes in front of each declaration others may use
    virtual double area() const = 0; // #error(P001): what several types share is an interface: 'const Shape = interface { fn area(self: *const Self) f64; };'
};

record Point(int x, int y) {} // #error(P001): a type is declared as a value: 'const Point = struct { x: i32, y: i32 };'
data class User(val name: String, var age: Int = 0) // #error(P001): a type is declared as a value
extension Point { func twice() -> Point { Point(x: x * 2) } } // #error(P001): a type's methods are written inside its braces

pub const Speaks = interface {
    String speak(); // #error(P001): a method starts with 'fn' and takes the value it's called on first
};

pub fn cpp() void {
    std::vector<int> v = {1, 2, 3}; // #error(P001): a declaration puts the name first, and a type takes its arguments in parentheses: 'var v: List(i32) = …'
    std::cout << "size " << 3 << std::endl; // #error(P001): printing is 'io.println(…)' (import std.io); values go in an interpolated string
    std::map<std::string, std::vector<int>> ages; // #error(P001): 'var ages: HashMap([]const u8, List(i32)) = …'
}

pub fn java(xs: []const u32) void {
    List<String> names = new ArrayList<>(); // #error(P001): 'var names: List([]const u8) = …'
    synchronized (xs) { } // #error(P001): a lock is a value here
    const ok = xs instanceof Speaks; // #error(P001): a value's type is known when compiling; which variant a union holds is asked with 'is': 'x is .dog'
}

pub fn swift(ages: []const u32) void {
    guard let age = ages.first() else { return } // #error(P001): what to do when it's null goes after '??': 'const x = f() ?? return;'
    when (ages.len) { 1 -> f(1); else -> f(2) } // #error(P001): 'when' is 'switch' here: 'switch (x) { 1 => …, in [2..5] => …, else => … }'
    for i in 0..<10 { } // #error(P001): a range that leaves its end out closes with ')': 'for i in [0..10)'
    var m: [String: Int] = 0; // #error(P001): a map's type is 'HashMap([]const u8, i32)'
}
