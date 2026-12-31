// 没有系统的目标上的钟：网页、Node 给（std/wasm/page.js 的 basalt_clock、basalt_offset）。
// 单片机上的定时器各家不一样：那边用到这里的，链接时说这两个没有定义，自己 export 一份就行

extern fn basalt_clock(wall: bool) f64; // 毫秒：墙上的钟从 1970 年起，不是的只往前走
extern fn basalt_offset(seconds: f64) i32; // 那一刻本地时间比 UTC 早几秒

pub fn clock_local_offset(t: i64) i32 {
    return basalt_offset(t as f64);
}

pub fn clock_monotonic_ns() u64 {
    return (basalt_clock(false) * 1_000_000) as u64;
}

// 墙上时间（1970 年起的微秒；网页只给到毫秒）
pub fn clock_unix_us() i64 {
    return (basalt_clock(true) * 1000) as i64;
}
