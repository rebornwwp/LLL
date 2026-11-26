const std = @import("std");

// Pattern: comptime 工厂函数返回类型 —— Zig 版“泛型/带参类型”
//
// Zig 没有 `template<T>` / `generics<T>` 语法。要把一个类型参数化，做法是写一个
// 参数为 comptime 的函数，让它返回一个类型：
//
//     fn Foo(comptime P: ...) type { return struct { ... }; }
//
// 这和 Zig 标准库的 `std.ArrayList(u8)`、`std.HashMap(K, V)` 是同一招。
// 本文件把两个常见形态放在一起对比：
//   1. 返回的类型【有状态】 → 字段 + 带 self 的方法
//   2. 返回的类型【无状态】 → 零字段 + 静态函数（只有类型别名能调）
//
// 顺带记录两个容易踩的坑：
//   - `const T = Factory(x)` 得到的是【类型别名】，不是实例
//   - 参数名不能和所在容器里的声明同名（fn x(x: i32) 会编译失败）
//
// 运行: zig build-exe factory-type.zig -O Debug && ./factory-type
// (本文件是讲解演示，不属于任何库，不进 zig build test)

// ============================================================
// ---- 1. 有状态：comptime 参数 + 运行时字段 ----

fn Counter(comptime STEP: usize) type {
    return struct {
        // STEP 是编译期常量，被烤进代码；value/tag 才是运行时状态，存在字段里
        value: usize = 0,
        tag: []const u8,

        const Self = @This();

        // 静态构造函数：通常用类型直接调 Counter(2).init("two")
        pub fn init(tag: []const u8) Self {
            return .{ .value = 0, .tag = tag };
        }

        // ① self: *Self —— 需要 var 实例，Zig 自动传 &obj，可以改状态
        pub fn add(self: *Self) void {
            self.value += STEP;
        }

        // ② self: Self —— 按值传，拿到副本，改它不影响原对象
        pub fn peek(self: Self) usize {
            return self.value;
        }

        // ③ 没有 self —— 静态函数，只能用 comptime 的 STEP，碰不到实例状态
        pub fn describe() void {
            std.debug.print("Counter(STEP={d})\n", .{STEP});
        }

        // 坑：参数名不能遮蔽同容器内的声明。
        // 这样写会报 error: function parameter shadows declaration of 'x'：
        //   pub fn x(x: i32) void { std.debug.print("{d}\n", .{x}); }
        // 换个参数名即可：
        pub fn printX(v: i32) void {
            std.debug.print("printX: {d}\n", .{v});
        }
    };
}

// ============================================================
// ---- 2. 无状态：结构体只是命名空间 ----

fn Scaler(comptime N: usize) type {
    return struct {
        // 没有任何字段。函数没有 self，N 在编译期就固定了。
        pub fn scale(x: usize) usize {
            return x * N;
        }
    };
}

pub fn main() void {
    // Counter(2) 与 Counter(3) 是两个不同的类型，不能互相赋值
    var c2 = Counter(2).init("two");
    var c3 = Counter(3).init("three");

    std.debug.print("types: {s} / {s}\n", .{ @typeName(@TypeOf(c2)), @typeName(@TypeOf(c3)) });

    c2.add();
    c2.add();
    c3.add();
    std.debug.print("c2 = {d}, c3 = {d}\n", .{ c2.peek(), c3.peek() }); // 4 / 3

    // 静态函数只能“通过类型”调用。
    // 注意：const Counter2 = Counter(2) 得到的是【类型别名】，不是实例！
    const Counter2 = Counter(2);
    Counter2.describe();
    Counter2.printX(42);
    // c2.describe();   // 编译失败: no member function named 'describe'
    // c2.printX(42);   // 同上

    // self: Self 是副本语义：copy.add() 不会影响 c2
    var copy = c2;
    copy.add();
    std.debug.print("after copy.add(): c2={d}, copy={d}\n", .{ c2.peek(), copy.peek() }); // 4 / 6

    // 无状态版本同理：const 拿到的是类型别名，用它调静态函数
    const Scaler10 = Scaler(10);
    std.debug.print("Scaler10.scale(7) = {d}\n", .{Scaler10.scale(7)}); // 70

    // 也可以真的造一个实例，它是 0 字节；但实例仍然不能调静态函数
    const scaler = Scaler10{};
    std.debug.print("size of scaler = {d}\n", .{@sizeOf(@TypeOf(scaler))}); // 0
    // scaler.scale(7); // 编译失败

    // 对应真实项目里的写法（mnist 训练）：
    //   const LossFn = nll.NLL(10);   // 类型别名，不是“损失函数对象”
    //   LossFn.nllInto(...);          // 通过类型调静态函数
    // 变量叫 loss_function 只是读起来像对象，本质仍是类型别名。
}

// ============================================================
// ---- 补充：为什么“文件也是一个 struct”这个直觉基本对 ----
//
// Zig 的文件（模块）和 struct 都是 container，里面装的是同类声明：
//   - 文件里的 pub fn / fn / pub const / const  ↔  struct 里的同名声明
//   - pub 的含义都是“容器外部可见”（对文件来说是别的文件）
//   - @import("nll.zig") 得到文件这个容器的命名空间，于是 nll.NLL(...) 调用它的 pub fn
//
// 区别只有两点：
//   1. 文件不能实例化、没有字段、没有 self；文件里的 var 是全局变量，不是字段
//   2. 文件里的 pub 控制跨文件可见性；struct 里的 pub 控制跨类型可见性
//
// 所以 nll.zig 实际上是两层容器：
//   外层 = 文件(nll.NLL 是它的 pub fn)
//   内层 = NLL() 返回的 struct(nllInto 是它的 pub fn)
