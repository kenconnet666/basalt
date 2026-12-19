// 数值：libm（basalt 写的 std/crt/libm）、浮点的乘加循环、整数的除法
extern fn sin(x: f64) f64;
extern fn exp(x: f64) f64;

var sink: f64 = 0;
var isink: u64 = 0;

bench "sin + exp 100 万次" {
    var s: f64 = 0;
    for i in [0..1_000_000) {
        const x = (i as f64) * 1e-6;
        s += sin(x) + exp(-x);
    }
    sink += s;
}

bench "矩阵乘 128 × 128（f64）" {
    const n = 128;
    var a: [n * n]f64 = undefined;
    var b: [n * n]f64 = undefined;
    var c: [n * n]f64 = #zero([n * n]f64);
    for i in [0 .. n * n) {
        a[i] = (i % 7) as f64;
        b[i] = (i % 5) as f64;
    }
    for i in [0..n) {
        for k in [0..n) {
            const aik = a[i * n + k];
            for j in [0..n) { c[i * n + j] += aik * b[k * n + j]; }
        }
    }
    sink += c[n * n - 1];
}

bench "整数：除法和取余 100 万次" {
    var s: u64 = 0;
    for i in [1..1_000_001) { s +%= (0xFFFF_FFFF_FFFF / (i as u64)) + (i as u64) % 97; }
    isink +%= s;
}
