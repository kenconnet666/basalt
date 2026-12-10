//! 包的根：别的包只看得见这里导出的（pub 的声明、pub import 转出的模块）
pub import .inner;

pub fn value() u32 {
    return 7;
}

pub fn uses_geo() u32 {
    return geo.area(2);
}

import geo;
