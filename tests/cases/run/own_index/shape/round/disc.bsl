import own.{Size};
import own;
import own.half;

pub fn disc(r: u32) Size { return own.Size{ .w = half(r) * 4, .h = r * 2 }; }
