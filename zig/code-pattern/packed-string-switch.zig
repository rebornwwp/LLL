const std = @import("std");

// Pattern: 短字符串匹配 → 长度分派 + 打包整数 switch（comptime 生成 key）
//
// 场景：把一个【固定、有限、短】的字符串集合映射到枚举/常量，
// 例如 safetensors 的 dtype 名（"F32"、"BF16"... 共 15 个，2~7 字节）。
//
// 朴素写法是 if-else 链 + std.mem.eql。实测（zig 0.17, ReleaseFast, aarch64）：
//   - if-else 链        ~12 ns/次（LLVM 对同长度后续候选退化成真函数调用）
//   - StaticStringMap   ~2 ns/次（短 key 哈希开销不小）
//   - 本文件的写法      ~1 ns/次（1 次加载 + ~4 次整数比较，与输入分布无关）
//
// 核心思路：
//   1. switch (str.len) 分派 —— 长度不匹配直接拒绝，不读内存；
//   2. 每组用 std.mem.readInt 把字节按小端读成整数（位宽 = 字节数）；
//   3. case 标签用 comptime 的 packKey("F32") 生成，不写裸魔数；
//   4. LLVM 看到整数常量 switch → 生成二分决策树，而不是串行比较。
//
// 汇编层面的两个细节：
//   - readInt(u16/u32) 在长度确认后就是单条 ldrh/ldr；小端目标 + .little 零字节交换；
//   - u24/u56 非原生位宽，LLVM 无法证明更宽的加载可读（可能跨页），
//     会逐字节加载再移位拼合 —— 多几条 ALU 指令，但无分支无调用，依然便宜。
//
// 安全防线（四层）：
//   - packKey 入口 @compileError：>8 字节的 key 编译期报错，信息指向调用处；
//   - switch coerce：key 放错长度组（如 4 字节 key 进 u24 组）编译期报错；
//   - 运行时长度分派：非法长度直接拒绝；
//   - 穷举测试：全量往返 + 非法输入，防止与枚举漂移。
//
// 运行: zig build-exe packed-string-switch.zig -O ReleaseFast && ./packed-string-switch
// 测试: zig test packed-string-switch.zig
// (本文件是讲解演示，不属于任何库；配套文档见 zig-perf-optimization-notes.md)

const Error = error{UnsupportedDtype};

const Dtype = enum {
    bool, u8, i8, f8_e5m2, f8_e4m3, i16, u16, f16, bf16, i32, u32, f32, f64, i64, u64,

    fn toString(self: Dtype) []const u8 {
        return switch (self) {
            .bool => "BOOL", .u8 => "U8", .i8 => "I8",
            .f8_e5m2 => "F8_E5M2", .f8_e4m3 => "F8_E4M3",
            .i16 => "I16", .u16 => "U16", .f16 => "F16", .bf16 => "BF16",
            .i32 => "I32", .u32 => "U32", .f32 => "F32", .f64 => "F64",
            .i64 => "I64", .u64 => "U64",
        };
    }
};

// comptime 翻译器：字符串 → 小端整数 key。
// - comptime_int 任意精度，计算本身永不溢出；
// - 返回 comptime_int（而非 u64）让它自动适配 u16/u24/u32/u56 各种 switch 位宽；
// - 上限 8 字节 = 打包方案的自然极限（u64），超了编译期报错。
fn packKey(comptime s: []const u8) comptime_int {
    if (s.len > 8) {
        @compileError(std.fmt.comptimePrint("packKey: '{s}' is {d} bytes; keys must be at most 8 bytes (u64)", .{ s, s.len }));
    }
    var key: comptime_int = 0;
    for (s, 0..) |c, i| key |= @as(comptime_int, c) << (8 * i);
    return key;
}

fn fromString(str: []const u8) Error!Dtype {
    switch (str.len) {
        2 => return switch (std.mem.readInt(u16, str[0..2], .little)) {
            packKey("U8") => .u8,
            packKey("I8") => .i8,
            else => Error.UnsupportedDtype,
        },
        3 => return switch (std.mem.readInt(u24, str[0..3], .little)) {
            packKey("F16") => .f16,
            packKey("F32") => .f32,
            packKey("F64") => .f64,
            packKey("I16") => .i16,
            packKey("I32") => .i32,
            packKey("I64") => .i64,
            packKey("U16") => .u16,
            packKey("U32") => .u32,
            packKey("U64") => .u64,
            else => Error.UnsupportedDtype,
        },
        4 => return switch (std.mem.readInt(u32, str[0..4], .little)) {
            packKey("BOOL") => .bool,
            packKey("BF16") => .bf16,
            else => Error.UnsupportedDtype,
        },
        7 => return switch (std.mem.readInt(u56, str[0..7], .little)) {
            packKey("F8_E5M2") => .f8_e5m2,
            packKey("F8_E4M3") => .f8_e4m3,
            else => Error.UnsupportedDtype,
        },
        else => return Error.UnsupportedDtype,
    }
}

pub fn main() void {
    // 全量往返演示
    inline for (@typeInfo(Dtype).@"enum".field_values) |value| {
        const d: Dtype = @enumFromInt(value);
        const s = d.toString();
        std.debug.print("{s:>7} -> {s}\n", .{ s, @tagName(fromString(s) catch unreachable) });
    }
    // 非法输入演示
    for ([_][]const u8{ "f32", "F33", "U128", "" }) |s| {
        const r = fromString(s);
        std.debug.print("{s:>7} -> {s}\n", .{ s, if (r) |_| "accepted?!" else |_| "UnsupportedDtype" });
    }
}

test "round-trips every dtype" {
    inline for (@typeInfo(Dtype).@"enum".field_values) |value| {
        const d: Dtype = @enumFromInt(value);
        try std.testing.expectEqual(d, try fromString(d.toString()));
    }
}

test "rejects invalid strings" {
    const invalid = [_][]const u8{
        "",     "f32",  "F33",      "F32X",    "F8_E5M3",
        "XX",   "BOOLEAN", "F16 ",  "U128",    "BF17",
        "a-very-long-invalid-dtype-string",
    };
    for (invalid) |s| {
        try std.testing.expectError(Error.UnsupportedDtype, fromString(s));
    }
}
