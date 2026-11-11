const std = @import("std");

// Zig 没有闭包(mikeinnes.io/posts/zig 的主题),但"函数带着环境跑"这件事有四层合法做法:
//   1. 只关闭 comptime 值      → 环境被烤进代码,不需要存在
//   2. struct 装运行时值       → 环境显式成为一个可命名的对象
//   3. 嵌入接口 + fieldParentPtr → 环境对调用方隐形(手写一条 [[Environment]])
//   4. JS 教科书闭包对译        → 前三层的综合应用
//
// 运行: zig build-exe closures.zig -O Debug && ./closures
// (本文件是讲解演示,不属于 zig-pflag 库,不进 zig build test)

// ============================================================
// ---- 1. 函数只能"关闭"comptime 值 ----
// comptime 生成的函数工厂:msg 必须是编译期已知的
fn Greeler(comptime msg: []const u8) type {
    return struct {
        fn call() void {
            std.debug.print("{s}\n", .{msg});
        }
    };
}

// 下面这个是不合法的(对应原文里引起编译错误的那类写法):
// JS:
//   function makeGreeter(name) { return function() { console.log(name); }; }
// Zig 想照抄:
// fn makeGreeter(name: []const u8) fn () void {
//     var captured = name;                        // 运行时局部变量
//     return struct {
//         fn call() void { std.debug.print("{s}", .{captured}); } // 错误:捕获不了 captured
//     }.call;
// }
// 原因:Zig 没有嵌套函数/匿名函数,压根没有"在函数体内再生成一个函数"这回事;
// 内层想引用的 captured 是运行时值,连编译期都不在,自然烤不进任何代码。

// ============================================================
// ---- 2. 想捕获运行时值:放进 struct,实例传来传去 ----
// JS 等价:  let count = 0; const tick = () => ++count;
// Zig 没有这种函数,那就直接给"环境+行为"建模: struct 字段 = 被捕获的变量,
// 方法 = 闭包体,self 指针就是"闭包对象"本身。
const Counter = struct {
    count: usize = 0,
    fn tick(self: *Counter) usize {
        self.count += 1;
        return self.count;
    }
};

// ============================================================
// ---- 3. 需要"隐藏"捕获内容(同一函数签名、不同行为):嵌入 + @fieldParentPtr ----
// JS 等价:  const makeWriter = (prefix) => (data) => console.log(`[${prefix}] ${data}`);
//           callThroughApi(makeWriter("runtime-prefix")); // API 只拿到一个函数
// Zig 里"只传一个函数又带着私有状态"做不到,于是把闭包拆成两半显式表示:
//   Writer.write 函数指针  ≈ 闭包的"函数"那半(调用方唯一能看见的东西)
//   PrefixWriter 实例       ≈ 闭包的"捕获环境"那半(调用方看不见)
//   @fieldParentPtr         ≈ 运行时把两半重新缝起来的那根针
// (对照 JS 引擎:函数指针 = 共享的字节码, PrefixWriter = 每次调用新建的 Context,
//  JS 里这条隐式链接叫函数对象的 [[Environment]] 内部槽,这里手写出来。)
const Writer = struct {
    write: *const fn (*Writer, []const u8) void, // 回调 API 只认这个"匿名接口"
};

const PrefixWriter = struct {
    base: Writer, // 嵌入接口
    prefix: []const u8, // 运行时值(prefix)活在 struct 里

    fn init(prefix: []const u8) PrefixWriter {
        return .{ .base = .{ .write = &writeImpl }, .prefix = prefix };
    }

    fn writeImpl(self: *Writer, data: []const u8) void {
        // 只拿到 *Writer,反推出持有它的 *PrefixWriter(0.17 两参数形式,父类型由返回类型推断)
        const pw: *PrefixWriter = @alignCast(@fieldParentPtr("base", self));
        std.debug.print("[{s}] {s}\n", .{ pw.prefix, data });
    }
};

fn callThroughApi(w: *Writer) void {
    w.write(w, "hello"); // API 端完全不知道 PrefixWriter 的存在
}

// ============================================================
// ---- 4. JS 教科书闭包的正面对译(MDN makeFunc/displayName) ----
//   function makeFunc() {
//     const name = "Mozilla";
//     function displayName() { console.log(name); }
//     return displayName;
//   }
//   const myFunc = makeFunc();
//   myFunc(); // "Mozilla" —— makeFunc 早就返回了,name 却被 myFunc 强行续命
//
// JS 的续命靠隐式 scope chain + GC:引擎里闭包 = JSFunction,一半指向共享字节码
// (SharedFunctionInfo),一半指向堆上环境(Context,name 住在它的 slot 里)。
// Zig 没有这两样,name 想活只有两条路——取决于它的值可不可知:

// 路 A:name 编译期已知("Mozilla" 是字面量,天然 comptime)→ 值烤进代码,
// 环境根本不需要存在(第 1 层)。返回物可以字面到就是一个 fn () void。
fn MakeFunc(comptime name: []const u8) type {
    return struct {
        fn displayName() void {
            std.debug.print("  [A comptime] {s}\n", .{name});
        }
    };
}

// 路 B:name 是运行时值(用户输入、上一行算出来的)→ 烤不进代码,
// 把"被捕获的变量"降级成 struct 字段(第 2 层),makeFunc 返回的是"环境+函数"
// 捆在一起的闭包对象——正是引擎里 JSFunction+Context 的明面版,只是 GC 那步
// 变成了你自己的事。
// 注:"Mozilla" 是字符串字面量=全程有效的静态数据,[]const u8 借用就够;
// 若 name 是运行时分配的堆串,就得 dupe 进字段 + 配一个 deinit(手工 GC)。
const DisplayName = struct {
    name: []const u8, // JS 里被闭包"续命"的 name,现在显式住在一个可命名的对象里

    fn call(self: DisplayName) void { // self = 闭包对象本身;第 3 层才需要指针+fieldParentPtr 隐藏
        std.debug.print("  [B runtime captured] {s}\n", .{self.name});
    }
};

fn makeFunc(name: []const u8) DisplayName {
    return .{ .name = name }; // ≈ JS 的 return displayName,只不过打包带走的是环境
}

// ============================================================
pub fn main() !void {
    std.debug.print("[1] comptime capture:\n", .{});
    const Hi = Greeler("hi (comptime captured)");
    Hi.call();

    std.debug.print("[2] struct = 显式闭包对象:\n", .{});
    var c = Counter{};
    std.debug.print("count = {d}\n", .{c.tick()});
    std.debug.print("count = {d}\n", .{c.tick()});

    std.debug.print("[3] 调用方只见函数指针,环境隐形:\n", .{});
    var pw = PrefixWriter.init("runtime-prefix");
    callThroughApi(&pw.base);

    std.debug.print("[4] MDN 教科书闭包 makeFunc/displayName 对译:\n", .{});
    const myFunc = MakeFunc("Mozilla").displayName; // ≈ const myFunc = makeFunc();(路 A)
    myFunc(); // 普通 fn () void,和 JS 一样当值传来传去
    const myEnv = makeFunc("Mozilla"); // ≈ const myFunc = makeFunc();(路 B)
    myEnv.call(); // JS 调 myFunc() 隐式带环境;Zig 调 myEnv.call() 显式把环境(self)传进去
}
