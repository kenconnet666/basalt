// 写学英语的软件时撞上的（2027-01-01）：几处说到点子上、一处误报
const Voice = struct { speak: *const extern fn (*Voice, u32) i32 }; // #error(P001): a pointer to a function is '*fn (…) R', C's and basalt's alike
