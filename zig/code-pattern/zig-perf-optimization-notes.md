# Zig 性能优化实践笔记 —— 以 `Dtype.fromString` 为例

日期: 2026-12-22 · 案例: safetensors-zg 仓库 `src/root.zig` 的 `Dtype.fromString`（safetensors header 解析热路径）
配套代码示例: [packed-string-switch.zig](packed-string-switch.zig) · 设计记录在 safetensors-zg 仓库 `docs/superpowers/specs/2026-12-22-dtype-fromstring-design.md`

## 案例结果

15 个 dtype 字符串（2~7 字节）到枚举的映射，zig 0.17 / ReleaseFast / aarch64 macOS：

| 实现 | 均匀分布 | 真实负载（F32/BF16/F16 为主） |
|---|---|---|
| 原版：固定顺序 `mem.eql` if-else 链 | ~12 ns | ~13 ns |
| A：按频率重排链条 | ~12 ns | ~5.6 ns |
| **B：长度分派 + 打包整数 switch（采用）** | **~1 ns** | **~1 ns** |
| C：`std.StaticStringMap` | ~2.2 ns | ~2.0 ns |

约 **12 倍**提速，且与输入分布无关。原代码注释声称"链条比 static map 快"，
实测在当前平台/编译器下已不成立——这是本案例的第一课。

## 方法论

### 1. 先测量，不信注释、不信直觉

- 旧注释的结论（链条 > static map）在 zig 0.17 + aarch64 上被实测推翻。
  编译器版本、目标架构变了，旧结论就可能失效。
- 优化前先在**临时目录**搭一次性 microbenchmark（spike），把候选方案全部放进去跑；
  数据赢了才进仓库，输了就保留现状并记录数据。
- 基准要点：
  - 计时前先做**正确性对拍**（所有合法输入 + 一批非法输入，各实现结果一致）；
  - `std.mem.doNotOptimizeAway` 防止编译器把整个循环折叠掉；
  - 多轮（如 30 轮）取 min/avg，先 warmup；
  - 设计两种分布：均匀 + 贴近真实负载，避免"只赢在一种输入上"。

### 2. 利用问题域的约束，把通用问题特化

safetensors 的 dtype 集合是**固定、有限、短字符串**（≤7 字节）。
通用方案（哈希表、逐串比较）没有利用这些约束；特化方案可以：

- 字符串集合固定 → 匹配可以变成**整数常量 switch**；
- 长度有限且已知 → 先按长度分派，每组一次加载就够；
- schema 固定 → 手写扫描器代替通用 JSON 库（本项目 `JsonScanner` 同理）。

### 3. 给编译器一个"可优化的形状"

这是本案例最核心的洞察：**源代码的结构决定 LLVM 能做什么**。

- `switch` 一组整数常量 → LLVM 生成二分决策树（~4 次比较，与输入无关）。
- 字符串 if-else 链 → LLVM 虽然会提取长度分派、内联前几个候选，
  但**同长度的后续候选退化成真正的函数调用**（每个 ~7 条传参指令 + `bl` + 被调体）。
  F32 排第 12 位，命中前要穿过 4~5 次调用——这才是 ~12 ns 的主因。

汇编层面的两个细节（读汇编才能发现）：

- `readInt(u16/u32)` 在长度已确认时就是**一条加载指令**（`ldrh`/`ldr`），
  小端目标 + `.little` 连字节交换都省了；
- `u24`/`u56` 等非原生位宽，LLVM **无法证明更宽的加载可读**
  （切片可能恰好 3 字节，多读可能跨页），会保守地逐字节加载再移位拼合。
  多几条 ALU 指令，但无分支无调用，依然便宜。不要为省这几条指令去假设
  "缓冲区至少可读 8 字节"——拿安全性换纳秒不值得。

### 4. 把工作移到编译期（comptime）

```zig
fn packKey(comptime s: []const u8) comptime_int {
    if (s.len > 8) {
        @compileError(std.fmt.comptimePrint(
            "packKey: '{s}' is {d} bytes; keys must be at most 8 bytes (u64)",
            .{ s, s.len },
        ));
    }
    var key: comptime_int = 0;
    for (s, 0..) |c, i| key |= @as(comptime_int, c) << (8 * i);
    return key;
}
```

- case 标签写 `packKey("F32")` 而不是裸魔数 `0x323346`：可读、不会手算错，
  运行时零开销（编译期算完）。
- `comptime_int` 任意精度，打包计算本身永不溢出；返回 `comptime_int`
  而非固定 `u64`，同一个函数自动适配 u16/u24/u32/u56 各种 switch 位宽。
- 用 `@compileError` 把误用拦在编译期，且错误信息指名道姓、指向调用处。

### 5. 正确性靠多层防线，不靠"看起来对"

| 层 | 拦什么 | 何时触发 |
|---|---|---|
| `packKey` 长度守卫 | >8 字节的 key | 编译期，清晰报错 |
| switch 类型 coerce | key 放错长度组（如 4 字节 key 进 u24 组） | 编译期 |
| 运行时 `str.len` 分派 | 非法长度输入 | 运行时，直接拒绝、不读内存 |
| 穷举测试 | 映射写错、与枚举漂移 | `zig build test` |

测试写法：`inline for (@typeInfo(Dtype).@"enum".field_values)` 全量往返
（`toString` → `fromString` == 原值），外加小写、近似 miss（"F33"、"F8_E5M3"）、
空串、超长等非法输入。未来加 dtype 时测试自动覆盖新成员。

### 6. 重构/优化的验证流程

1. **先写特征测试（characterization tests），对旧实现跑绿**——确立行为基线；
2. 替换实现，测试保持绿（行为等价的重构，测试本来就该对旧代码通过）；
3. 跑项目全量测试 + 端到端 benchmark，确认无回归；
4. 有疑问就**读汇编**（`zig build-obj -O ReleaseFast` + `objdump -d`，
   用 `export fn` 强制保留符号），把"为什么快/慢"落到指令层面，
   而不是停留在猜测。

## 可复用的检查清单

- [ ] 旧结论/注释在当前编译器版本和目标上还成立吗？先测。
- [ ] 问题域有哪些约束（固定集合？短 key？已知长度？）可以特化？
- [ ] 我的代码结构给了编译器优化空间吗（整数 switch vs 字符串链）？
- [ ] 能移到 comptime 的计算移了吗？魔数有可读的生成方式吗？
- [ ] 误用会在编译期被拦下吗？错误信息看得懂吗？
- [ ] 基准有正确性对拍、防折叠、多轮、多分布吗？
- [ ] 特征测试先行、全量测试、端到端验证都跑了吗？
- [ ] 性能结论有汇编或数据支撑，而不是"我觉得"？
