// GPU 的内建（syntax.md 第 19.2 节；总表在 builtins.bsl，std.gpu 包着它们）

import std.io;
import .hir;
import basalt.platform.target as platform;

// GPU 的内建（syntax.md 第 19.2 节，std.gpu 包着它们）：#gpu_id(.global / .local / .group / .groups) 是 #Vector(3, u32)，
// #gpu_barrier() 等工作组里的都到这里、共享内存的写都看得见。只在 GPU 的目标上能生成（生成时报 S033：std.gpu 的 inline 函数
// 在宿主的构建里也会按自己查一遍，检查时不能报）
pub fn gpu_builtin(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (name == "gpu_barrier")
        return if (takes(b, n, name, args.len, 0)) intrinsic(b, tt.void_t, s, .gpu_barrier, &.{}) else error_expr(b, s);
    if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
    const which: []const u8 = if (args[0].data == .enum_lit) member_name(b, args[0], name) else "";
    const op: hir.Intr = if (which == "global") .gpu_global_id
        else if (which == "local") .gpu_local_id
        else if (which == "group") .gpu_group_id
        else if (which == "groups") .gpu_num_groups
        else {
            rep(b, "S002", args[0].span, $"'#gpu_id' takes .global, .local, .group or .groups");
            return error_expr(b, s);
        };
    return intrinsic(b, tt.vector(tt.int_t(32, false, false), 3, 0), s, op, &.{});
}

// 纹理坐标的类型：1D 是标量，2D 是二维向量，3D 和 2D 数组是三维向量（数组的第三个分量是层）
pub fn tex_coord_type(b: *Body, comp: *Type, dim: u8) *Type {
    if (dim == 3) return comp;
    return b.tt().vector(comp, if (dim == 0) 2 else 3, 0);
}

// #gpu_sample(tex, samp, uv)：隐式 LOD 的采样（@fragment 里），#gpu_sample_level(tex, samp, uv, lod)：指定 LOD；
// tex 是 gpu.Texture2D(f32)、samp 是 gpu.Sampler、uv 是 #Vector(2, f32)、lod 是 f32；结果是 #Vector(4, f32)
pub fn gpu_sample_builtin(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const level = name == "gpu_sample_level";
    if (!takes(b, n, name, args.len, if (level) 4 else 3)) return error_expr(b, s);
    const vec4 = tt.vector(tt.float_t(.f32), 4, 0);
    const tex = expr(b, args[0], null);
    if (is_err(tex.ty)) return error_expr(b, s);
    if (tex.ty.data != .gpu_tex or tex.ty.data.gpu_tex.elem == null) {
        rep(
            b, "S002", args[0].span,
            $"the first argument of '#{name}' is a texture (gpu.Texture2D(f32) …), found {tname(b, tex.ty)}"
        );
        return error_expr(b, s);
    }
    if (!tex.ty.data.gpu_tex.elem.is_float()) {
        rep(
            b, "S002", args[0].span,
            $"an integer texture can't be sampled (no filtering): read it with gpu.load(tex, coord, lod)"
        );
        return error_expr(b, s);
    }
    const samp = expr(b, args[1], tt.gpu_tex(null, 0));
    // 坐标：2D 是 #Vector(2, f32)；3D、2D 数组是 #Vector(3, f32)（数组的第三个是层）
    const uv = expr(b, args[2], tex_coord_type(b, tt.float_t(.f32), tex.ty.data.gpu_tex.dim));
    if (level) {
        const lod = expr(b, args[3], tt.float_t(.f32));
        return intrinsic(b, vec4, s, .gpu_sample_level, &.{ tex, samp, uv, lod });
    }
    return intrinsic(b, vec4, s, .gpu_sample, &.{ tex, samp, uv });
}

// #gpu_load(tex, coord, lod)：按整数坐标取一个像素（不用采样器，不插值）：tex 是 gpu.Texture2D(f32 / i32 / u32) 这些、coord 是 #Vector(2, i32)
//（3D 和 2D 数组是 #Vector(3, i32)，数组的第三个是层）、lod 是 i32；结果是 #Vector(4, 纹理的分量类型)
pub fn gpu_load_builtin(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const tex = expr(b, args[0], null);
    if (is_err(tex.ty)) return error_expr(b, s);
    if (tex.ty.data != .gpu_tex or tex.ty.data.gpu_tex.elem == null) {
        rep(
            b, "S002", args[0].span,
            $"the first argument of '#gpu_load' is a texture (gpu.Texture2D(f32) …), found {tname(b, tex.ty)}"
        );
        return error_expr(b, s);
    }
    if (tex.ty.data.gpu_tex.dim == 4) {
        rep(
            b, "S002", args[0].span,
            "'#gpu_load' can't read a cube texture (SPIR-V's OpImageFetch and WGSL's textureLoad don't take cubes): use gpu.sample"
        );
        return error_expr(b, s);
    }
    const coord = expr(b, args[1], tex_coord_type(b, tt.int_t(32, true, false), tex.ty.data.gpu_tex.dim));
    const lod = expr(b, args[2], tt.int_t(32, true, false));
    return intrinsic(b, tt.vector(tex.ty.data.gpu_tex.elem, 4, 0), s, .gpu_load, &.{ tex, coord, lod }); // 像素是纹理的分量类型（f32、i32、u32）的四元组
}

// 图形着色器的内建（std.gpu 包着它们）：#gpu_vertex_index() / #gpu_instance_index() 是 u32（@vertex 里），#gpu_frag_coord() 是 #Vector(4, f32)
//（@fragment 里：窗口坐标），#gpu_set_position(v) 写 @vertex 的裁剪空间位置（#Vector(4, f32)）；
// #gpu_ddx(x) / #gpu_ddy(x)：x（浮点或浮点的向量）在右边、下边那个像素上差多少，#gpu_discard()：这个像素不画了（都在 @fragment 里）
pub fn gpu_stage_builtin(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const vec4 = tt.vector(tt.float_t(.f32), 4, 0);
    if (name == "gpu_set_position") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return intrinsic(b, tt.void_t, s, .gpu_set_position, &.{expr(b, args[0], vec4)});
    }
    if (name == "gpu_ddx" or name == "gpu_ddy") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const x = check(b, args[0], null);
        if (is_err(x.ty)) return x;
        const e = if (x.ty.data is .vector v) v.elem else x.ty;
        if (!e.is_float()) {
            rep(b, "S002", args[0].span, $"'#{name}' takes an f32 or a vector of f32, found {tname(b, x.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, x.ty, s, if (name == "gpu_ddx") .gpu_ddx else .gpu_ddy, &.{x});
    }
    if (!takes(b, n, name, args.len, 0)) return error_expr(b, s);
    if (name == "gpu_discard") return intrinsic(b, tt.void_t, s, .gpu_discard, &.{});
    if (name == "gpu_frag_coord") return intrinsic(b, vec4, s, .gpu_frag_coord, &.{});
    return intrinsic(
        b,
        tt.int_t(32, false, false),
        s,
        if (name == "gpu_vertex_index") .gpu_vertex_index else .gpu_instance_index,
        &.{}
    );
}

// #gpu_module("k.bsl") / #gpu_module("k.bsl", "amdgcn-amdhsa")：那个模块按 spirv-vulkan（或写的目标）编成的 .spv / .hsaco 的字节（syntax.md 第 19.2 节：构建时编、嵌进程序）
pub fn on_gpu_module(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (args.len != 1 and args.len != 2) {
        rep(b, "S010", n.span, $"'#gpu_module' takes 1 or 2 arguments, got {args.len}");
        return error_expr(b, s);
    }
    var gpu_target: []const u8 = "spirv-vulkan";
    if (args.len == 2) {
        const te = ct_known(expr(b, args[1], tt.slice(tt.u8_t(), true)));
        if (is_err(te.ty)) return error_expr(b, s);
        if (te.data != .str) {
            rep(b, "S019", args[1].span, $"the target must be known at compile time");
            return error_expr(b, s);
        }
        const known = platform.parse(te.data.str) ?? {
            rep(b, "S004", args[1].span, $"unknown target '{te.data.str}'");
            return error_expr(b, s);
        };
        if (!known.is_gpu()) {
            rep(b, "S033", args[1].span, $"'{te.data.str}' is not a GPU target");
            return error_expr(b, s);
        }
        gpu_target = te.data.str;
    }
    const pe = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
    if (is_err(pe.ty)) return error_expr(b, s);
    if (pe.data != .str) {
        rep(b, "S019", args[0].span, $"the path must be known at compile time");
        return error_expr(b, s);
    }
    const path = io.path.sibling(b.al(), b.x.c.src().path, pe.data.str); // 相对源文件；绝对路径照用
    if (!io.exists(io.blocking(), path)) {
        b.x.c.w.embedded.push(b.x.c.w.a, .{ .path, .gpu = gpu_target, .failed = true });
        rep(b, "S004", args[0].span, $"cannot read '{path}'");
        return error_expr(b, s);
    }
    const hook = b.x.c.w.opts.gpu_build;
    if (hook == null) return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = "" }); // LSP 的分析：不编（计算核的文件自己按包的 "target" 查）
    const spv = hook.f(hook.ctx, path, gpu_target, b.x.c.w.a);
    if (spv == null) {
        const w = b.x.c.w;
        w.embedded.push(w.a, .{ .path, .gpu = gpu_target, .failed = true });
        if (!w.gpu_failed)
            rep(b, "S004", args[0].span, $"the GPU module '{pe.data.str}' doesn't build (its errors are above)");
        w.gpu_failed = true;
        return error_expr(b, s);
    }
    b.x.c.w.embedded.push(b.x.c.w.a, .{ .path, .data = spv, .gpu = gpu_target }); // 计算核改了，宿主跟着重新生成（同 #embed_file）
    return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = spv });
}
