const std = @import("std");

/// Trait 示例：用“编译期 struct 装一组函数/值”来表达类型契约。
/// 这不是语言特性，只是一种 Zig 约定（受 OCaml module / Rust trait 启发）。
/// 参考: https://www.axelmagn.com/blog/202610-zig-traits/ (We Have Traits at Home)

/// 辅助函数：把 Impl 里的字段/声明组装成一个 Trait 实例，减少样板代码。
/// 兼容 Zig 0.17.x（Type.Struct 使用 field_names，而非新版本的 fields）。
pub fn impl(comptime Trait: type, comptime Impl: type) Trait {
    comptime {
        var result: Trait = undefined;
        for (@typeInfo(Trait).@"struct".field_names) |name| {
            @field(result, name) = @field(Impl, name);
        }
        return result;
    }
}

/// Trait 定义：T 在 empty / combine 下构成一个 Reducer。
/// 除了“必须提供”的字段，还可以附带默认方法（如 reduce）。
pub fn Reducer(comptime T: type) type {
    return struct {
        empty: T,
        combine: *const fn (T, T) T,

        pub fn reduce(self: @This(), xs: []const T) T {
            var accum = self.empty;
            for (xs) |x| {
                accum = self.combine(accum, x);
            }
            return accum;
        }
    };
}

// -------- 具体实现（同一个类型可以有多套 trait 实现） --------

const sum_trait = impl(Reducer(i32), struct {
    pub const empty: i32 = 0;
    pub fn combine(x: i32, y: i32) i32 {
        return x + y;
    }
});

const product_trait = impl(Reducer(i32), struct {
    pub const empty: i32 = 1;
    pub fn combine(x: i32, y: i32) i32 {
        return x * y;
    }
});

/// 也可以不用 impl，手动构造 trait 实例（更显式）。
const max_trait = Reducer(i32){
    .empty = std.math.minInt(i32),
    .combine = struct {
        fn f(x: i32, y: i32) i32 {
            return @max(x, y);
        }
    }.f,
};

/// 消费 trait 的函数：不关心“怎么算”，只按 trait 契约调用。
fn reduceWith(comptime T: type, reducer: Reducer(T), xs: []const T) T {
    return reducer.reduce(xs);
}

pub fn main() !void {
    const xs = [_]i32{ 1, 2, 3, 4, 5 };

    const sum = sum_trait.reduce(&xs);
    const product = product_trait.reduce(&xs);
    const max_val = reduceWith(i32, max_trait, &xs);

    std.debug.print("xs      = {any}\n", .{xs});
    std.debug.print("sum     = {d}\n", .{sum}); // 15
    std.debug.print("product = {d}\n", .{product}); // 120
    std.debug.print("max     = {d}\n", .{max_val}); // 5

    // 编译期也能用：trait + 函数都可在 comptime 求值
    comptime {
        const v = sum_trait.reduce(&[_]i32{ 10, 20, 30 });
        if (v != 60) @compileError("unexpected");
    }
}
