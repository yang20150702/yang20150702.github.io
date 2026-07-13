---
layout: post
title: "强化学习推理尾延迟全栈根因分析（中）：微架构、虚拟化与解决方案"
date: 2026-07-02
tag:
- rl
comments: false
mathjax: true
---

> **摘要**：本文承接上篇对应用层和系统层的诊断，深入微架构层（CPU Cache 一致性、MESI 协议、内存带宽）和虚拟化层（VMware拓扑欺骗、co-scheduling 互锁），揭示尾延迟的真正物理根因——不是代码缺陷或参数调优不足，而是**主动穿透抽象的紧密依赖与抽象泄漏的交叉放大**：应用层为性能主动穿透 Ray/Linux 抽象，而虚拟化层承诺失信使优化基础被破坏，两者叠加产生 4 个数量级的延迟放大。最终给出弃虚拟化走裸金属 + K8s 的完整迁移方案与验证指标。

## 术语表

| 缩写/术语 | 全称 | 说明 |
|-----------|------|------|
| RL | Reinforcement Learning | 强化学习 |
| SL | Supervised Learning | 监督学习（行为策略） |
| SHM | Shared Memory | 共享内存（POSIX `shm_open`） |
| NUMA | Non-Uniform Memory Access | 非一致性内存访问 |
| CCD | Core Complex Die | AMD CPU 的计算芯片单元 |
| IOD | I/O Die | AMD CPU 的 I/O 中枢芯片 |
| MESI | Modified/Exclusive/Shared/Invalid | CPU cache 一致性协议 |
| CFS | Completely Fair Scheduler | Linux 默认调度器 |
| SCHED_FIFO | — | Linux 实时调度策略 |
| OV | OpenVINO | Intel OpenVINO框架 |
| vCPU | Virtual CPU | 虚拟化 CPU |
| pCPU | Physical CPU | 物理 CPU 核心 |
| K8s | Kubernetes | 容器编排平台 |
| p999 | — | 99.9 百分位延迟 |
| deschedule | — | 线程被换出 CPU 的空窗时间 |
| co-scheduling | — | 虚拟化平台多 vCPU 协同调度 |
| first-touch | — | Linux NUMA 首次访问内存分配策略 |
| xGMI | — | AMD 跨 Socket 互连总线 |
| RPC | Remote Procedure Call | 远程过程调用 |
| Ray | — | 分布式计算框架 |

## 回顾

上篇从应用层和系统层两个维度出发，诊断了 Ray 框架下 SHM 通信架构的设计优势与局限。我们分析了 Infer Actor 的三代演进（基础版 → 亲和性版 → 隔离版），揭示了推理线程与 gRPC 线程的 CPU 竞争模式；在系统层，我们澄清了 CPU 亲和性与 NUMA 内存亲和性的本质区别，并发现了关键缺口——项目实现了精细的三级绑核，却缺失了 `mbind` 级别的内存亲和性控制。

系统层诊断的最终结论是：在物理机（NUMA=2）上，配合 `numactl --membind` 可以修复大部分局部性问题；但在虚拟机（NUMA=1）内，系统层的修复能力被彻底瘫痪。这意味着真正的瓶颈在更底层——我们必须穿透微架构层与虚拟化层才能找到答案。


## 第五部分：微架构层诊断——Cache 一致性与跨节点访问

系统层的诊断止步于"NUMA 拓扑被抹平"。但即便拓扑正确，CPU 内部的微架构行为（cache 一致性协议、跨 Socket 访问延迟、内存带宽）是否也会贡献尾延迟？本章逐项排查。

### 5.1 物理拓扑：从核心到 Socket 的层次结构

要理解微架构行为，首先需要建立对底层硬件的正确认知。以下是单台物理服务器（双路 EPYC 9634）的真实拓扑：

```
物理服务器（1 台）
├── Socket 0（CPU 插槽 0）
│   ├── CCD 0  ── 8 核 ── 32MB L3 (CCD 内共享)
│   ├── CCD 1  ── 8 核
│   ├── ... (共 12 CCD)
│   ├── IOD（I/O Die）── Infinity Fabric 连接所有 CCD
│   └── DDR5 控制器 ── 4 通道 DDR5-4800 ── 本地内存
│       └── = NUMA Node 0
│
├── Socket 1（CPU 插槽 1）
│   ├── CCD 12 ── 8 核
│   ├── ... (共 12 CCD)
│   └── DDR5 控制器 ── 4 通道 DDR5-4800 ── 本地内存
│       └── = NUMA Node 1
│
└── xGMI 互连（Socket 0 ⇄ Socket 1）
    └── 带宽 ~384 GB/s（双向），延迟 ~200-250ns
```

**关键延迟数据**（从 CPU 核心视角）：

| 访问目标 | 路径 | 典型延迟 |
|---------|------|---------|
| L1 cache（核内，32KB） | 私有 | ~1ns |
| L2 cache（核内，1MB） | 私有 | ~4ns |
| L3 cache（CCD 内，32MB） | CCD 内 8 核共享 | ~12-15ns |
| **本地 NUMA 内存**（同 Socket DDR5） | CPU → IOD → 内存控制器 → DDR5 | **~80-120ns** |
| **远端 NUMA 内存**（跨 Socket xGMI） | CPU → IOD → xGMI → 对端 IOD → 对端 DDR5 | **~200-250ns** |

> **参考**：AMD EPYC 9004 Architecture Whitepaper — Infinity Fabric 与 xGMI 延迟特性；AMD Publication 56693 Chapter 7 — Cache Coherence and NUMA。

从延迟层级可以清晰看到：跨 Socket 访问的延迟（200-250ns）是本地访问（80-120ns）的约 2-3 倍。这一差异在普通应用中可能微不足道，但在高频、低延迟要求的 SHM 通信场景下，累积效应不可忽视。

### 5.2 SHM 通信的 False Sharing 风险点

真正的 false sharing 风险在 `_states[256]` 数组。

```python
# SHM 队列元数据——紧邻排列的三个数组
self._states = np.ndarray((self.slot_count,), dtype=np.int32,
                           buffer=self.shm.buf, offset=0)
self._request_lens = np.ndarray((self.slot_count,), dtype=np.int32, ...)
self._response_lens = np.ndarray((self.slot_count,), dtype=np.int32, ...)
```

`_states` 是 256 元素 int32 数组（1024 字节），紧跟 `_request_lens`（1024B）和 `_response_lens`（1024B）。

**Cache line 分析**：
- x86-64 cache line = 64 字节
- 每个 int32 = 4 字节，每 cache line 容纳 16 个槽位
- 256 槽位跨 256/16 = **16 条 cache line**

**False sharing 机制**：多 Actor 并发 `submit_request` 写入 `_states[slot_idx]` 时，若两个 slot 落在同一 cache line，MESI 协议将触发 invalidation 广播——即使它们操作的是不同的逻辑槽位。

> **参考**：CSAPP (Computer Systems: A Programmer's Perspective) 第 12.6 节 — false sharing 的定义与机制。

### 5.3 False Sharing 的量化评估

通过量级估算可以判断 false sharing 是否构成真实瓶颈：

- 每次 MESI invalidation 代价：~100-200ns（同 node）/ ~200-400ns（跨 node）
- 5 Actor 并发提交，若 slot 落同一 line → 5 次跨核 invalidation
- 每步额外延迟：~1-5μs

**但实际影响极小**，原因有三：

1. **`fcntl.flock` 已串行化所有槽位操作**——同一时刻只有一个线程操作 `_states`，MESI invalidation 被互斥锁天然抑制
2. **槽位操作低频**——每次推理才操作一次，远非热路径
3. **碰撞概率低**——256 槽位跨 16 cache line，碰撞概率约 6.25%

**结论**：False sharing 的 μs 级开销被推理的 ms 级开销完全淹没（占 157ms 的 0.001-0.003%）。

### 5.4 带宽瓶颈的排除

内存带宽是否构成瓶颈？这是高频被问及的问题。业务内存带宽消耗由两部分组成：**推理数据传输**（SHM 队列）和 **RL 模型权重更新**（Ray Object Store）。

#### 5.4.1 推理数据传输（SHM 队列）

| 项目 | 数值 | 说明 |
|------|------|------|
| 单次推理数据量 | 16KB (request) + 32KB (response) = **48KB** | `request_bytes=16384, response_bytes=32768` |
| 每 Actor 单步推理次数 | ≤ **6**（5 条路 + 1 个控制英雄，去重后最多 6 个 unique heroes） | — |
| 步频率 | ~6 step/s | 实测 |
| **推理数据持续带宽** | 6 × 48KB × 6/s = **~1.73 MB/s** | — |

> **注**：这里有一个容易被混淆的概念。原始论述中"3-4MB/step"混淆了模型权重文件大小（~2GB/SL 模型）与每次推理传输的特征数据量（48KB）。推理时只传输特征向量和动作概率分布，模型权重在初始化时加载后不再传输。

#### 5.4.2 RL 模型权重更新（Ray Object Store）

采样 Actor 需要定时从 Learner 拉取最新的 RL 模型权重：

| 项目 | 数值 | 说明 |
|------|------|------|
| RL 模型权重大小 | ~50MB（MmdnnMicroHalf，项目组使用） | 实测 |
| 权重发布周期 | Learner 每 **100 训练步** 发布一次（`cache_intervals=100`） | 配置参数 |
| 权重拉取周期 | ModelDispatcher 每 **3s** 轮询一次（`sync_weights_ref_time_intervals=3`） | 配置参数 |
| 传输机制 | Ray Object Store：`ray.put(weights)` → ObjectRef → `ray.get(weights)` | 框架机制 |
| **权重更新等效带宽** | 50MB ÷ 3s ≈ **~16.7 MB/s**（最坏情况） | — |

> Ray Object Store 有同节点零拷贝优化：若 Learner 和 Actor 在同一节点，`ray.get()` 走共享内存，不消耗 DDR5 带宽。跨节点时才走网络 + 内存带宽。此处按最坏情况（跨节点全量传输）估算。

#### 5.4.3 汇总

| 带宽来源 | 持续带宽 | 备注 |
|----------|---------|------|
| SHM 推理数据 | ~1.73 MB/s | 每 Actor，特征向量传输 |
| RL 权重更新 | ~16.7 MB/s | 跨节点最坏情况，每 3s 一次尖峰 |
| **合计（最坏）** | **~18.4 MB/s** | — |
| 可用带宽 | **153.6 GB/s**（4 通道 DDR5-4800/Socket） | — |
| 利用率 | 18.4 MB/s ÷ 153.6 GB/s ≈ **0.012%** | — |

**结论**：即使计入 RL 模型权重更新，内存带宽利用率仍不足 0.02%。带宽完全不是瓶颈，延迟和缓存一致性流量才是关注焦点。

### 5.5 Socket 通信的微架构鲁棒性对比

从微架构视角看，Socket 通信与 SHM 通信呈现出一种有趣的对称性：

- **Socket**：`sk_buff` 由内核 slab 管理，分配独立物理页，无跨进程 cache line 共享 → 无 false sharing
- **代价**：多 2 次拷贝 + pickle 序列化
- **含义**：Socket 上限低但稳定，SHM 上限高但敏感

这一对比在下文的虚拟化层分析中将被进一步放大——在 NUMA 拓扑被欺骗的环境中，Socket 的"多拷贝"反而成了某种保护。

### 5.6 微架构层结论

汇总微架构层的全部排查结果：

- 微架构层代价（μs 级）远小于观测到的尾延迟（ms 级）
- False sharing 是真实风险但非主要矛盾——`fcntl.flock` 串行化天然抑制了大部分碰撞
- 内存带宽完全不是瓶颈（利用率 < 0.02%）
- 跨 Socket 延迟（200-250ns）虽有影响，但仍在 μs 级
- **微架构层分析无法解释 400ms 级尾延迟**

真正的"换出者"在更底层——必须进入虚拟化层诊断。

## 第六部分：虚拟化层诊断——VMware拓扑欺骗与 co-scheduling

微架构层的所有分析都假设"操作系统能看到真实的硬件拓扑"。但在虚拟化环境中，这一假设不再成立。本章揭示VMware如何通过三重拓扑欺骗瘫痪上层所有优化手段，以及 co-scheduling 如何成为尾延迟的直接物理原因。

### 6.1 三重拓扑欺骗（基于 `lscpu` 实测对比）

| 维度 | 物理机实测 | VM 实测 |
|------|-----------|---------|
| Socket 数 | 2 | **88**（欺骗） |
| NUMA 数 | 2（node0/1） | **1**（抹平） |
| CCD/L3 实例 | 24（真实 CCD） | 88（伪造） |

VM 内部将每个 vCPU 上报为独立的 "Socket"（单核插槽），NUMA 节点数为 1：

```
# VM 内部 lscpu 关键字段
CPU(s):              88              # 虚拟节点 B
Core(s) per socket:  1
Socket(s):           88              # ← 每个核都是独立 Socket！
NUMA node(s):        1               # ← NUMA 被抹平

# 物理服务器 lscpu 关键字段
CPU(s):              168
Core(s) per socket:  84
Socket(s):           2               # ← 真实双路
NUMA node(s):        2               # ← 真实 NUMA
```

这组数据揭示了虚拟化环境中最危险的抽象泄漏：Guest OS 看到的拓扑与物理拓扑完全脱节。88 个"Socket"意味着内核认为所有核心之间都是跨插槽通信，而"NUMA=1"则意味着内核认为所有内存都是等距的——这两个谎言共同构成了一套自洽但完全错误的拓扑模型。

### 6.2 拓扑欺骗对 Linux 内核子系统的瘫痪效应

| 内核子系统 | 物理机 | VM | 后果 |
|-----------|--------|-----|------|
| NUMA 内存策略 | `set_mempolicy`/`mbind` 可选 node | 无 node 可选 | **失效** |
| First-touch 策略 | 物理页落触发 CPU 所在 node | 只有 1 node，无落点区分 | **失效** |
| CPU 亲和性间接效应 | 绑核 → 影响 first-touch | vCPU→pCPU 由虚拟化平台决定 | **失效** |
| 内核调度器 | 2 Socket → 局部多核优化 | 88 Socket → 误用全局同步锁 | **退化** |

> **参考**：Brendan Gregg, *Systems Performance*, 2nd Ed., 第 7.4 节 — NUMA 与虚拟化拓扑问题。

上篇中我们花了大量篇幅分析的 NUMA 修复手段——`mbind`、`numactl --membind`、first-touch 策略——在 VM 环境下全部失效。不是因为代码有问题，而是因为这些系统调用的前置条件（NUMA > 1）不再满足。

### 6.3 拓扑欺骗对 SHM 通信的破坏

这是本诊断中最关键的发现之一：SHM 在 NUMA=1 的虚拟化环境中的性能退化不是线性的，而是结构性的。

- **物理页落点失控**：Linux 以为在 node0，实际物理页由 hypervisor 散布在两 Socket
- **SHM 丧失局部性**：同 node 优势消失——"零拷贝"变成了"零控制"
- **SHM vs Socket 优势缩小**：从理论 5-10× 降到实际 2-3×
- **False sharing 加剧**：物理页散布 → cache line 跨 Socket

**关键洞察**：SHM 的零拷贝优势在 NUMA=1 时变成了劣势——"零拷贝"意味着物理页固定，而固定的物理页可能持续位于远端 NUMA 节点。Socket 的"多拷贝"反而成了优势——每次拷贝都是新的本地内存分配，内核有机会选择本地物理页。

这解释了为什么在某些 VM 环境中，Socket 通信的尾延迟反而比 SHM 更稳定：不是 Socket 更快，而是 Socket 对 NUMA 拓扑错误的容忍度更高。

### 6.4 共享内存、CPU、Socket、NUMA 的系统性关系

要理解 SHM 与 Socket 为何在 NUMA 面前表现迥异，需厘清四者的层次关系。

**SHM 通信的数据路径**：客户端 CPU → 写入 SHM 物理页 P → Infer Actor CPU → 读同一物理页 P → L3 → 计算。物理页 P 只能存在于一个 NUMA 节点。

**Socket 通信的数据路径**：客户端 CPU → pickle → TCP send buffer（内核在客户端本地 NUMA 分配）→ loopback → kernel skb → recv buffer（内核在服务端本地 NUMA 分配）→ 反序列化 → 新建 numpy（服务端本地 NUMA）。

| NUMA 场景 | SHM 通信 | Socket 通信 |
|-----------|---------|------------|
| 物理机，NUMA=2，同节点 | 物理页本地，双方 ~80-120ns。**最优** | 多 2 次拷贝+序列化。**次优** |
| 物理机，NUMA=2，跨节点 | 物理页在一端，另一方跨 xGMI ~200-250ns。**退化** | send/recv buffer 各自本地。**无退化** |
| VM，NUMA=1 | first-touch 失效，物理页由 hypervisor 随意放置。**不可控** | kernel buffer 动态分配。**相对可控** |

**核心矩阵**：

```
                    CPU 亲和性            NUMA 内存策略          共享内存
                    (sched_setaffinity)  (set_mempolicy/mbind)  (shared_memory)
控制对象            线程在哪些核运行      内存页在哪个 NUMA      多进程共享同一物理页
依赖 NUMA 拓扑      否                   是（需 NUMA > 1）      间接（通过 first-touch）
VM (NUMA=1) 是否生效  生效                失效                  生效但局部性失控
对 SHM 延迟影响      间接                 直接                  定义通信本身
对 Socket 延迟影响   间接                 弱                    不适用
```

> **参考**：Linux kernel `mm/page_alloc.c` — `__alloc_pages` 默认本地 NUMA 优先；Linux kernel docs: `numa_memory_policy.rst`；Linux man page `move_pages(2)` — 物理页迁移需显式调用。

### 6.5 VMware co-scheduling 的宏观停顿（真正杀手）

前面三节讨论了拓扑欺骗如何瘫痪了局部性优化，但这些都在 μs 级别。真正导致 400ms 级尾延迟的，是VMware的 co-scheduling 机制。

**根因**：88 vCPU > 84 pCPU/Socket → 跨 Socket 凑核。

单颗物理 CPU 仅 84 核。VM 配置 88 核，虚拟化平台必须跨插槽凑核。VM-A 占满 CPU 0 后向 CPU 1 借 4 核，VM-B 占满 CPU 1 后向 CPU 0 借 4 核，形成交叉重叠：

```
物理 CPU 0 (84核)               物理 CPU 1 (84核)
┌─────────────────────┐        ┌─────────────────────┐
│ VM-A: 84核          │        │ VM-B: 84核          │
│ VM-B: 4核 (借调)    │        │ VM-A: 4核 (借调)    │
└─────────────────────┘        └─────────────────────┘
  88 vCPU > 84 pCPU              88 vCPU > 84 pCPU
      交叉重叠 ──────────────────→ 互锁
```

VMware对多核大规格虚拟机采用 **严格协同调度（Relaxed Co-Scheduling）**：vCPU 必须同时调度才能推进。当 VM-A 需要 CPU 0 上被 VM-B 借走的 4 核时，必须等待 VM-B 释放——而 VM-B 可能同时正在等待 VM-A 释放 CPU 1 上的核。这种互锁的轮转重试周期在 **50-470ms** 级别。

> **参考**：VMware vSphere Documentation "CPU Scheduling in VMware ESXi" — 讨论了多 vCPU 虚拟机在超分配场景下 co-scheduling 的开销非线性增长特性。

**实测对比**：

| 环境 | `p999_deschedule_ms` |
|------|---------------------|
| VMware（`rt_runtime_us=950000`，SCHED_FIFO 可用） | ≈ 0.02ms |
| VMware（`rt_runtime_us=500000`） | 400-470ms |
| VMware（`rt_runtime_us=800000`） | 55-147ms |

> 注：0.02ms 并非裸金属实测值，而是 VMware 在 SCHED_FIFO 可用 + RT 预算充裕（950000μs）时的最优下限。

`rt_runtime_us` 是 cgroup 中实时调度组的运行时预算。当设置为 500ms（500000μs）时，co-scheduling 的停顿完全暴露，p999 飙升至 400-470ms。当提升到 800ms 时有所缓解（55-147ms），但仍是理想配置下的数千倍。

### 6.6 co-scheduling 如何成为 deschedule 的直接原因

现在我们可以完整回答上篇提出的两个核心问题：

- **"换出者"**：VMware co-scheduling 强制换出（凑核失败时，vCPU 被暂停）
- **"阻止者"**：VMware等待对端 VM 释放物理核（互锁，双方都在等待对方）

关键机制：即使推理线程使用 SCHED_FIFO（Linux 最高实时优先级），指令也卡在半空中——因为 **vCPU 根本不在 pCPU 上运行**。操作系统层面的调度优先级在 hypervisor 的 vCPU 调度面前完全无效。

**这解释了为什么应用层/系统层的所有优化全部失效**：不是优化做得不够好，而是优化的作用层级（应用层、系统层）在虚拟化层的宏观停顿面前被完全淹没。

### 6.7 虚拟化层结论

- VMware拓扑欺骗瘫痪了系统层的所有 NUMA 修复手段
- VMware co-scheduling 是 `deschedule` 尾延迟的直接物理原因
- 应用层/系统层/微架构层优化（μs 级）被虚拟化停顿（ms 级）完全淹没——量级差 3-4 个数量级
- 唯一出路：弃虚拟化，恢复正确的 NUMA 拓扑暴露

## 第七部分：代价分层排序与瓶颈定位

经过四层（应用层、系统层、微架构层、虚拟化层）的逐层诊断，我们可以对所有代价来源进行统一排序。

### 7.1 VM 环境下的代价分层（量化）

| Tier | 代价来源 | 量级 | 占比 |
|------|---------|------|------|
| **0** | 虚拟化平台VMWare co-scheduling 互锁 | **50-470ms** | 真正杀手 |
| **1** | OpenVINO执行 | **16-50ms** | 算力瓶颈 |
| **2** | SHM `await_response` 轮询 + flock | **0.5-5ms** | 设计开销 |
| **3** | 跨 node 延迟（xGMI） | **~50-75μs** | 0.03% |
| **4** | `_states[]` false sharing | **~1-5μs** | 0.001% |
| **5** | 内存带宽 | ~0 | 不存在 |

这张表清晰地展示了一个事实：**Tier 0 的代价是 Tier 1-5 总和的 10-100 倍**。无论我们在 Tier 1-5 投入多少优化努力，都不可能消除 Tier 0 的 400ms 级停顿。

### 7.2 优先级修正：原分析重心的偏差

在诊断过程中，我们发现最初的优化思路存在显著偏差：

- 原论述聚焦 Tier 3-4（微架构层，μs 级），投入了大量精力分析 false sharing 和跨 Socket 延迟
- 实际瓶颈在 Tier 0（虚拟化层，ms 级）——量级差 4 个数量级
- 微架构层优化被虚拟化停顿完全淹没
- **修复优先级：Tier 0 > Tier 1 > Tier 2 >> Tier 3 > Tier 4**

这不是说微架构层分析没有价值——它帮助我们排除了大量干扰因素，并建立了对系统行为的完整理解。但在资源有限的情况下，必须将精力集中在量级最大的瓶颈上。

### 7.3 各层修复手段的有效性矩阵

| 修复手段 | 作用层级 | 物理机效果 | VM 效果 |
|---------|---------|----------|---------|
| CPU 亲和性 | 系统层 | 部分 | 失效 |
| NUMA 绑定 | 系统层 | 完全 | 失效 |
| SCHED_FIFO | 系统层 | 微弱 | 有害 |
| cache 对齐 | 微架构层 | 微弱 | 微弱 |
| 弃虚拟化 | 虚拟化层 | N/A | 根治 |

这张矩阵揭示了一个残酷的现实：在 VM 环境下，**所有上层优化手段的有效性都被虚拟化层的拓扑欺骗和 co-scheduling 所扼杀**。不仅失效，某些手段（如 SCHED_FIFO）在 `rt_runtime_us` 配置不当的情况下甚至是有害的——它会触发 cgroup throttling，反而加剧延迟。

## 第八部分：解决方案与迁移论证

基于前七部分的诊断结论，本章给出从问题到方案的完整论证。

### 8.1 方案方向：弃虚拟化走裸金属

虚拟化层是 Tier 0 瓶颈，应用层/系统层无法修复。结论明确且唯一：弃虚拟化，直接将物理服务器作为 K8s 物理节点管理。

这一方案与项目既有结论一致——在多次内部技术讨论中，"去虚拟化"已经被识别为提升采样性能的关键路径。本文的诊断工作为这一结论提供了从应用层到虚拟化层的完整因果链。

### 8.2 裸金属 + K8s 方案

```yaml
# K8s kubelet 配置
kind: KubeletConfiguration
cpuManagerPolicy: static
  # 容器独占物理核，拒绝 cgroups 分时复用
topologyManagerPolicy: single-numa-node
  # Pod 绑定到单个 NUMA 节点
```

**效果**：

1. **恢复 NUMA 拓扑正确暴露**（`lscpu` NUMA=2）——系统层所有修复手段重新生效
2. **消除 co-scheduling**（无虚拟化层）——Tier 0 瓶颈消失
3. **SHM 物理页局部性可控**——可由 `numactl --membind` 保证
4. **两个 Pod 物理级分家**——在物理芯片、内存通道、L3 缓存上实现完全隔离

> **参考**：Kubernetes CPU Manager Documentation — `cpuManagerPolicy: static` 与 `topologyManagerPolicy: single-numa-node`。

### 8.3 代码层补充优化（裸金属环境下）

在迁移到裸金属后，以下代码层优化将产生实质性收益（在 VM 环境下这些优化被完全淹没）：

1. **补 NUMA 内存亲和性**：在 `create_shared_inference_queue` 后对 SHM fd 调用 `mbind(MPOL_BIND, node0)` 硬绑定物理页落点，彻底消除跨 Socket 访问的 200-250ns 延迟。

2. **`_states[]` 加 cache line padding**：每 slot 64B 对齐，消除 false sharing 的理论风险。虽然在当前负载下影响极小（0.001%），但作为防御性编程值得投入。

3. **评估移除 SCHED_FIFO**：收益 < 1.2%，而风险（cgroup throttling、CAP_SYS_NICE 依赖）不成比例。裸金属环境下 `nice(-20)` 配合正确的 CPU 亲和性已足够。

> **参考**：`mbind(2)` — "set the memory policy for a memory range"；AMD EPYC 9004 Guide 第 6 章。

### 8.4 通信选型决策框架

基于全栈诊断的结论，我们提炼出 SHM vs Socket 的决策树：

- **选 SHM** 当且仅当：同机 + NUMA 正确暴露 + 可配内存绑定
- **选 Socket** 当：跨机 / NUMA 不可靠 / 延迟宽松 / 需可调试

**项目场景**：裸金属 + K8s 下 SHM affinity 模式最优——物理页本地、零拷贝、最短延迟路径。

> **参考**：Linux `shm_overview(7)`。

### 8.5 迁移验证指标

| 指标 | 当前（VM） | 目标（裸金属） | 降幅 |
|------|-----------|--------------|------|
| `p999_deschedule` | 400-470ms | < 1ms | **400×** |
| `lscpu` NUMA node(s) | 1 | 2 | 恢复真实拓扑 |
| `numastat` SHM 物理页落点 | 不可控 | 预期 node | 可验证 |
| `step_elapsed` p999/p50 比值 | 高 | 趋近 1 | 稳定性 |

这些指标构成了迁移验证的量化基线。`p999_deschedule` 从 400-470ms 降至 < 1ms 是核心目标；`lscpu` NUMA 节点数从 1 恢复到 2 是拓扑正确性的快速检查；`numastat` 验证 SHM 物理页确实落在预期节点，是内存局部性的最终确认；`step_elapsed` p999/p50 比值趋近 1 说明尾延迟已被消除。

## 过渡

本文从微架构层和虚拟化层两个维度，完成了对推理尾延迟的深层诊断。微架构层的排查排除了 false sharing 和带宽瓶颈的嫌疑；虚拟化层的分析锁定了真正的根因——VMware co-scheduling 互锁导致的 400ms 级宏观停顿。基于四层代价排序，我们论证了弃虚拟化走裸金属 + K8s 的迁移方案及其验证指标。

**下篇将从抽象边界反思和 SHM 通信深度解析的角度，完成全栈诊断的闭环**。我们将追问：主动穿透抽象与抽象泄漏的交叉放大，背后的深层机制是什么？SHM 通信架构在正确的硬件拓扑下还有哪些未被挖掘的优化空间？这些问题将帮助我们从"找到问题"走向"系统性预防"。
