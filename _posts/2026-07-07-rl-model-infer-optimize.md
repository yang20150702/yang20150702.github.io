---
layout: post
title: "CPU 上 RL 模型推理优化的最佳实践"
date: 2026-07-14
tag:
- rl
comments: false
mathjax: true
mermaid: true
---

## 一、RL Actor 推理的特殊性

在讨论"怎么优化"之前，先明确"为什么需要单独优化"——RL Actor 的推理与常见推理场景有根本差异：

| 维度 | 训练推理 / 模型服务 | RL Actor 推理 |
|---|---|---|
| `batch_size` | ≥1（批处理，追求高吞吐） | **=1**（每步决策，一次一个样本） |
| 设备 | GPU | **CPU**（GPU 留给 Learner 做训练） |
| 优化目标 | 吞吐最大化（samples/s） | **延迟最小化**（阻塞采样循环） |
| 梯度计算 | 需要 | **不需要**（纯推理） |
| 精度要求 | 严格 | **可容忍微小误差**（探索噪声会掩盖） |
| 调用频率 | 偶发（一个 batch 跑完再跑下一个） | **极高**（训练全周期可达 40M 次） |
| 计算形态 | GEMM（矩阵×矩阵，高算术强度） | **GEMV/低批量卷积**（批=1，memory-bound） |

**关键推论**：标准推理优化的经验——大 batch 摊薄开销、GPU kernel fusion、量化校准——**不能直接照搬**。RL 推理优化是一个独立的技术分支，需要独立的分析框架和优化策略。

> **参考**：`torch.inference_mode()` 官方文档 [PyTorch Docs](https://pytorch.org/docs/stable/generated/torch.inference_mode.html)；CPU autocast 行为说明 [PyTorch AMP Docs](https://pytorch.org/docs/stable/amp.html#cpu-op-specific-behavior)。

## 二、完整优化历程

### 基线测量

```
rl_forward_ms    = 45.9ms   (模型前向，占 RL 推理总耗时的 77%)
rl_total_ms      = 59.3ms   (完整 RL 推理：特征提取 + 张量化 + 前向 + 采样)
decision_step_ms = 191.0ms  (决策步总耗时，包含游戏逻辑等非 RL 开销)
```

**第一步永远是可观测性**。开通 `detailed` 级别的 metrics 后，`rl_forward_ms` / `rl_feature_ms` / `rl_tensorize_ms` / `rl_action_sample_ms` 四个子项独立可见——这意味着每个优化方向的效果都可以**精确量化**，而不是凭感觉说"好像快了"。

---

### 第 1 层：消除梯度追踪开销 → 46ms（−7%）

**优化前**：
```python
@torch.no_grad()  # 关闭梯度计算，但保留 autograd 视图跟踪
def get_action(self, env, account, ...):
```

**优化后**：
```python
@torch.inference_mode()  # 关闭梯度 + 禁用版本计数器 + 禁用视图跟踪
def get_action(self, env, account, ...):
```

`inference_mode()` 是 PyTorch 1.9 引入的 `no_grad()` 现代升级版 [PyTorch docs](https://pytorch.org/docs/stable/generated/torch.inference_mode.html)。在 CPU 纯推理场景下，它不仅禁用 autograd，还关闭了 tensor 的版本计数器（version counter）和视图跟踪，给 TorchDynamo 提供最极致的静态语义保证。中间 tensor 算完即可被内存分配器回收，降低内存带宽压力。

**实测**：−3ms（约 7%），零风险，应作为所有 RL 推理的**默认配置**。

> **兼容性保障**：`moment` dict 中所有 tensor 在存入前已转为 Python int/float/numpy（`agent_rl.py:143-149`），不参与后续 autograd，升级完全安全。

---

### 第 2 层：降精度推理——整个优化的核心战役

这是整个优化历程中**最关键也最具教训**的一步。经历了两次尝试才找到正确方案。

#### 2.1 第一次尝试：仅 `autocast(bf16)` → 退化到 100ms ❌

**方案**（模型权重保持 FP32 + autocast 按需降精度）：
```python
with torch.amp.autocast(device_type="cpu", dtype=torch.bfloat16, enabled=True):
    output = model(input)  # runtime 100ms ❌ （反而退化 2.2×！）
```

**期望**：Conv2d / Linear 自动降为 bf16，利用 AVX-512-BF16 指令加速。单层 Conv2d 微基准确实有 **1.7×** 加速。

**实际**：整体模型从 46ms **反向退化到 100ms**（退化 2.2×）。

**根因分析**——这是本文最重要的技术洞察：

autocast 的降精度策略是**选择性**的：它对 Conv2d / Linear 等计算密集型算子降为 bf16，但对 LayerNorm / SiLU 等归一化和激活函数**保持 fp32**（因为这些算子无 BF16 加速 kernel）。当模型权重为 FP32 时，每次 forward 中会发生：

```
Linear ──bf16──→ LayerNorm ──fp32──→ Linear ──bf16──→ SiLU ──fp32──→ Linear
   ↑                   ↑                   ↑                   ↑
 将 FP32 权重        将 bf16 输入         将 FP32 权重         将 bf16 输入
 cast 到 bf16        cast 回 fp32        cast 到 bf16         cast 回 fp32
```

**问题的本质**：在 GPU 上，`tensor.to(dtype)` 本质上是寄存器级的位宽截断，几乎免费。但在 CPU 上，`tensor.to(dtype)` = **malloc + memcpy**，每次都是物理内存分配和数据搬运。

本例中，权重 cast（FP32→BF16，约 35 次）+ 边界 cast（bf16↔fp32，约 65 次）= **约 100 次/forward**。每次约 0.5ms，累计 ≈ **54ms** 的纯 cast 开销，远超 GEMM 加速收益（约 −4ms）。净效果：**+50ms 退化**。

> 💡 **核心教训**：CPU 上的 dtype cast 不是"类型标注"，而是物理内存操作。微基准（单层 Conv2d 1.7× 加速）不能代表系统性能——因为微基准中 cast 只发生 2 次，而完整模型中发生 100 次。

#### 2.2 第二次尝试：`model.to(bf16)` + `autocast(bf16)` → 34ms ✅

**方案**（当前最优部署配置）：
```python
# __init__: 权重直接以 bf16 存储，一步消除权重 cast
self.model = MmdnnMicro(hero_id).to(torch.bfloat16)

# get_action: autocast 保留启用，处理输入 dtype 不匹配
with torch.amp.autocast(device_type="cpu", dtype=torch.bfloat16, enabled=True):
    output = model(feature_tensor)  # runtime 34ms ✅
```

**为什么两者共存反而有效**：`model.to(bf16)` 解决了**主要矛盾**——权重不再是 FP32，autocast 不再需要每次 forward 把 FP32 权重 cast 到 BF16（省掉约 35 次 cast）。此时约 100 次 cast 减少到约 35 次（仅剩边界 cast）。`autocast` 保留的作用是将 float16 的 feature 输入在 dispatch 层高效提升到 bf16，避免 Python 显式 `.to()` 的额外 dispatch 开销。

**关于 BF16 精度**：BF16（Brain Floating Point）格式为 1 位符号 + 8 位指数 + 7 位尾数，与 FP32（1+8+23）共享相同的指数范围 [IEEE 754-2008 / Intel, 2018]。这意味着**无动态范围溢出风险**（不会出现 FP16 常见的 inf/nan），但尾数精度从 23 位降至 7 位，相对精度约 0.78%。对于 RL 推理场景，探索噪声（exploration noise）通常足以掩盖这一精度损失。

**精度验收**：
```python
# 单样本误差验证
diff = (model_fp32(x) - model_bf16(x).float()).abs().mean().item()
assert diff < 0.01  # ✅ 通过

# 训练一致性验证
# 1,000ep 后 action_kl_div 偏差 < 10% → ✅ 通过
```

> **参考**：Intel BF16 硬件支持 [Intel AVX-512 BF16](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-deep-learning-boost-new-instruction-bfloat16.html)；PyTorch CPU AMP [PyTorch AMP docs](https://pytorch.org/docs/stable/amp.html#autocasting)。

#### 2.3 实测验证：autocast ON vs OFF

在完成模型改造后，我们对比了 autocast ON 与 OFF 的实际表现：

| 配置 | `rl_forward_ms` | 说明 |
|------|----------------|------|
| `autocast(bf16)` + `model.to(bf16)` ✅ | **34.1ms** | 当前最优 |
| 纯 `model.to(bf16)`（autocast OFF）| 35.2ms | **+3.2% 退化**（非加速） |

**分析**：关闭 autocast 并未带来加速，反而轻微退化。原因是 `forward()` 中显式的 `.to(target_dtype)` 调用需要 4 次 Python→C++ dispatch 往返，而 autocast 在 C++ operator dispatch 层自动完成类型转换——高频调用下，dispatch 开销的细微差异会累积。

> ⚠️ **此前乐观预测"关闭 autocast 可降至 ~28ms"已被实验推翻。保留最终可复现的实测数字 34.1ms。**

#### 2.4 补充分析：autocast 独立使用何时有效

`model.to(dtype)` 是解决**权重 cast 开销**的关键手段。autocast 单独使用的退化条件：

1. `batch_size = 1`（GEMV/memory-bound）—— 大 batch GEMM 可摊薄 cast 开销
2. 设备为 **CPU** —— GPU 上 dtype cast 接近免费
3. 模型权重为 **FP32** 且加速/非加速算子交替密集（交替次数 > 20）

如果模型权重已转为目标 dtype（如 `model.to(bf16)`），autocast 的负面作用被大幅削弱，可作为辅助手段处理输入 dtype 不匹配。在高频调用场景下，autocast 的 dispatch 层转换反而比 Python 显式 `.to()` 更高效。

---

### 第 3 层（预研）：`torch.compile` → 预期 22–28ms

```python
# 一行改动，编译器自动完成算子融合和代码生成
self._compiled_forward = torch.compile(
    self.model, 
    mode='reduce-overhead'  # 减少 Python→C++ dispatch 往返
)
```

TorchDynamo 将前向图捕获为静态 FX Graph，AOTAutograd 跳过反向图编译，Inductor 生成优化的 C++ kernel 并融合逐元素操作。

### 优化效果总览

```
已部署（inference_mode + model.to(bf16) + autocast(bf16)）:
  rl_forward_ms:    46ms → 34ms   (−26%, 1.35×)
  rl_total_ms:      59ms → 46ms   (−22%)
  decision_step_ms: 191ms → ~165ms (−14%)

待验证:
  torch.compile:    34ms → 22–28ms（理论预期）
```

## 三、可复用的通用优化方法论

### 完整 5 步流程

```
Step 1: 建立可观测基线
  └─ FP32 下记录 rl_forward_ms / rl_total_ms / decision_step_ms

Step 2: 模型结构分析
  └─ 统计算子类型 + 加速/非加速算子交替次数
     (交替 > 20 次 → 锁定 model.to(dtype) 而非纯 autocast)

Step 3: 逐算子微基准
  └─ Conv2d / Linear / LayerNorm / SiLU 各测一次
     加速比 > 1.2× 才值得继续推进

Step 4: 系统级验证 (完整模型)
  └─ dtype 追踪 hook 确认零额外 cast
     rl_forward_ms 必须 < 基线

Step 5: 训练一致性验证
  └─ 至少 1,000 episode 全量训练
     action_kl_div 偏差 < 10%
```

### 三个决策门

| 门 | 通过条件 | 不通过则 |
|----|---------|---------|
| 算子加速 | 逐类型加速比 > 1.2× | 放弃降精度 |
| 系统验证 | `rl_forward_ms < 基线` + 零额外 cast | 回 Step 2 重分析 |
| 训练验证 | KL 偏差 < 10% | 回退 FP32 |

### 工具箱

**微基准模板**（快速判断降精度是否有收益）：
```python
def bench(op, shape, dtypes=[torch.float32, torch.bfloat16], iters=100):
    for dt in dtypes:
        x = torch.randn(*shape).to(dt)
        m = op.to(dt).eval()
        t0 = time.perf_counter()
        for _ in range(iters): m(x)
        t = (time.perf_counter()-t0)/iters*1000
        print(f"{dt}: {t:.1f}ms")
```

**dtype 追踪 hook**（确认无意外 cast——这是最重要的诊断工具）：
```python
for name, m in model.named_modules():
    m.register_forward_hook(
        lambda m,i,o,n=name: print(
            f"[{n}] {[t.dtype for t in i if hasattr(t,'dtype')]} → "
            f"{[t.dtype for t in (o if isinstance(o,tuple) else (o,)) if hasattr(t,'dtype')]}"
        )
    )
```

**精度验收**：
```python
diff = (model_fp32(x) - model_bf16(x).float()).abs().mean().item()
assert diff < 0.01
```


## 四、避坑指南

| 反模式 | 表现 | 教训 |
|--------|------|------|
| **微基准乐观主义** | 单层 Conv2d 1.7× 加速，完整模型 2.2× 退化 | 微基准排除了系统交互（100 次 cast），必须用完整模型验证 |
| **GPU 经验照搬** | 假设 CPU 上 autocast ≈ CUDA 上 autocast | CPU 的 `tensor.to()` = malloc+memcpy，GPU 上 = 寄存器截断——本质不同 |
| **忽略算子排列** | 100 次边界 cast 成为性能杀手 | 优化前必须统计算子类型和交替模式 |
| **跳过训练验证** | 推理加速但模型不收敛 | 至少 1,000ep 全量验证 |
| **过度优化** | 为 2ms 引入 100 行代码 | 收益 < 5% 且代码量 > 50 行 → 放弃 |

## 五、总结

### 优化优先级（从高到低，收益递减）

```
Layer 0: 可观测性    ← 先能测量，才能优化
Layer 1: inference_mode()   ← 零风险，7% 收益，应默认开启
Layer 2: model.to(dtype)    ← 30% 收益，需精度验证
Layer 3: torch.compile      ← 需编译器环境，收益待实测
Layer 4: 算子级深度优化      ← 长期投入，边际收益递减
```

### 五条核心原则

1. **可观测 → 可优化**。先上 detailed metrics，让每个优化方向的效果可量化。

2. **model.to(dtype) 是 CPU 降精度推理的必选项**。纯 autocast 在 CPU + batch=1 + 密集交替排列时几乎必然退化。

3. **微基准 ≠ 系统验证**。单层加速比不能反映系统级交互（dtype cast 叠加效应）。

4. **RL 推理对精度损失天然容忍**。探索噪声掩盖 ±0.1% 的 logit 误差，这让 BF16 等激进优化成为可能。

5. **CPU 上的 dtype cast 是隐形性能杀手**。GPU 上几乎免费（寄存器级），CPU 上是 malloc+memcpy——这是本文最重要的底层认知，也是绝大多数 GPU 推理优化经验在 CPU 上失效的根本原因。

### 📚 参考

- PyTorch `inference_mode` 文档：https://pytorch.org/docs/stable/generated/torch.inference_mode.html
- PyTorch CPU AMP 文档：https://pytorch.org/docs/stable/amp.html#cpu-op-specific-behavior
- Intel BF16 硬件支持说明：https://www.intel.com/content/www/us/en/developer/articles/technical/intel-deep-learning-boost-new-instruction-bfloat16.html
- IEEE 754-2008 浮点标准（BF16 格式定义）
- oneDNN BF16 支持：https://oneapi-src.github.io/oneDNN/dev_guide_bfloat16.html
