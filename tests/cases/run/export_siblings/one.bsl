pub export fn plugin() i32 { return 1; }
pub fn both() i32 { return plugin() + 1; }
