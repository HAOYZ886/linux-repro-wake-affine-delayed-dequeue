---
title: Linux 调度器笔记：wake_wide()、record_wakee() 与 LLC 域深度解析
date: 2026-12-09
updated: 2026-12-09
baseline: Linux-6.14.0-g676e8cf70cb0 (commit 676e8cf70cb0)
tags:
  - Linux
  - Kernel
  - Scheduler
  - CFS
  - EEVDF
  - LLC
---

# Linux 调度器笔记：`wake_wide()`、`record_wakee()` 与 LLC 域深度解析

> **一句话核心结论**
>
> `record_wakee()` 负责记录各任务切换唤醒对象的频率（`wakee_flips`），`wake_wide()` 再用它与当前 **LLC 域的核数（`sd_llc_size`）**对表：当检测到双方存在大规模、非对称的 **M:N 唤醒关系**（较慢一方足够热 `>= sd_llc_size`，且较快一方频率达到其 `sd_llc_size` 倍以上，意味着活跃伙伴数已撑破单个 LLC）时，就会及时叫停 `wake_affine()` 的亲和拉拢——防止它把任务不断吸回同一个 LLC 域，造成本 LLC 核负载飙升、缓存激烈争抢，而其他 LLC 域却处于“清闲”状态、与负载均衡形成拉锯。

---

## 一、LLC 域与 `sd_llc_size`：按缓存层级划边界，用逻辑 CPU 数量量大小

### 1. LLC 是什么？

**LLC = Last Level Cache（末级缓存）**，即 CPU 核心访问主存（DRAM）之前的**最后一层片上共享缓存**。具体对应哪一级物理缓存取决于微架构：

- **带 L3 的主流处理器**（x86 桌面/服务器、ARMv8.2+ DynamIQ 共享 L3 多核 SoC）：LLC 通常是 **L3 Cache**。
- **不带 L3 的多核 SoC**（如经典 ARM Cortex-A53 4 核共享 L2，或 4 小核 + 2 大核各自共享独立 L2、无 L3 的嵌入式 SoC）：LLC 就是各自共享的 **L2 Cache**。

### 2. LLC 与任务亲和性的关系

需要区分两层“亲和性”：
- **硬亲和（`p->cpus_ptr` / `sched_setaffinity`）**：限制任务允许运行在哪些核上，属于约束边界，与 LLC 无直接绑定。
- **调度器的缓存亲和（Cache Affinity）**：调度器内部保留热缓存的软偏好，其**核心参考边界就是 LLC**：
  1. **同 LLC 内找空闲核**：唤醒快路径 `select_idle_sibling()` 优先在 `sd_llc`（同一个 LLC 域）内搜寻空闲核（[fair.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/fair.c#L7921)），同 LLC 内跨核迁移依然可以命中末级缓存。
  2. **判断两核是否共享 LLC**：通过 `cpus_share_cache()` 直接比较两个 CPU 的 `sd_llc_id`，达到 `O(1)` 判定（[core.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/core.c#L3913-L3919)）：
     ```c
     bool cpus_share_cache(int this_cpu, int that_cpu)
     {
     	if (this_cpu == that_cpu)
     		return true;

     	return per_cpu(sd_llc_id, this_cpu) == per_cpu(sd_llc_id, that_cpu);
     }
     ```
  3. **唤醒亲和 vs 跨 LLC 负载均衡**：`wake_affine()` 倾向把 wakee 拉到 waker 所在 CPU/LLC 吃缓存红利；而在负载均衡或跨域唤醒中，跨越不含 `SD_SHARE_LLC` 的调度域迁移需要更高代价门槛（例如 `cache_nice_tries`）。

### 3. 调度域层级与硬件掩码

内核在 `default_topology[]`（[topology.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/topology.c#L1755-L1769)）自底向上构建调度域：

`SMT`（超线程）→ `CLS`（共享 L2 的 Cluster）→ `MC`（多核共享末级缓存）→ `PKG` / `NUMA`（封装/节点）。

其中 `SMT`、`CLS`、`MC` 三层会携带 `SD_SHARE_LLC` 标志，而更上层的 `PKG`/`NUMA` 不带该标志（[topology.h](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/include/linux/sched/topology.h#L34-L53)）：
- **x86**：`MC` 层的 `cpu_coregroup_mask()` 直接返回共享同一块 LLC 的 CPU 位图 `cpu_llc_shared_mask(cpu)`（[smpboot.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/arch/x86/kernel/smpboot.c#L601-L604)）。
- **ARM / ARM64**：`cpu_coregroup_mask()` 从 NUMA 节点、`core_sibling` 和硬件探测到的 `llc_sibling` 中取最小子集（[arch_topology.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/drivers/base/arch_topology.c#L750-L763)）。

### 4. `sd_llc`、`sd_llc_size` 与 `sd_llc_id` 的定义

这三个变量均以 **per-CPU** 形式定义，并在调度域构建或热插拔更新时由 `update_top_cache_domain()` 写入（[topology.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/topology.c#L672-L702)）：

```c
DEFINE_PER_CPU(struct sched_domain __rcu *, sd_llc);
DEFINE_PER_CPU(int, sd_llc_size);
DEFINE_PER_CPU(int, sd_llc_id);

static void update_top_cache_domain(int cpu)
{
	struct sched_domain_shared *sds = NULL;
	struct sched_domain *sd;
	int id = cpu;
	int size = 1;

	sd = highest_flag_domain(cpu, SD_SHARE_LLC);
	if (sd) {
		id = cpumask_first(sched_domain_span(sd));
		size = cpumask_weight(sched_domain_span(sd));
		sds = sd->shared;
	}

	rcu_assign_pointer(per_cpu(sd_llc, cpu), sd);
	per_cpu(sd_llc_size, cpu) = size;
	per_cpu(sd_llc_id, cpu) = id;
	rcu_assign_pointer(per_cpu(sd_llc_shared, cpu), sds);
...
```

要点：
1. **`highest_flag_domain(cpu, SD_SHARE_LLC)`**：沿调度域链表自底向上取**最高一层**带 `SD_SHARE_LLC` 的域（例如 `SMT` 和 `MC` 都带该标志时取覆盖面更大的 `MC`），缓存到 `sd_llc`。
2. **`sd_llc_size = cpumask_weight(sched_domain_span(sd))`**：统计该域 CPU 位图中在线逻辑 CPU（含 SMT 超线程）的总个数。
3. **`sd_llc_id`**：取位图中第一个 CPU 编号作为域唯一 ID。
4. **退化兜底与 per-CPU 原因**：若无 `SD_SHARE_LLC` 域（`sd == NULL`），`sd_llc_size = 1`；做成 per-CPU 是为了适配异构集群（不同 LLC 核数不同）或 CPU 热插拔场景。

### 5. 常见硬件拓扑与 `sd_llc_size` 对照

| 硬件拓扑示例 | 末级缓存（LLC）所在层级 | LLC 域数量 | 单域 `sd_llc_size`（逻辑 CPU 数） |
| :--- | :--- | :---: | :---: |
| ARM 4×Cortex-A53（共享 L2，无 L3） | L2 Cache | 1 | 4 |
| ARM 4 小核 + 2 大核（各自共享独立 L2，无 L3） | L2 Cache | 2 | 小核域 = 4，大核域 = 2 |
| ARM DynamIQ 8 核（整簇共享 L3） | L3 Cache | 1 | 8 |
| AMD EPYC/Ryzen（每 CCX 8 核 16 线程共享 L3） | L3 Cache（按 CCX 划分） | 芯片 CCX 数 | 16 |
| Intel 单路/双路 16 核 32 线程（每路共享 L3） | L3 Cache（按 Socket 划分） | 1（单路）/ 2（双路） | 32 |

---

## 二、源码链路：`record_wakee()`、`wake_wide()` 与 `select_task_rq_fair()`

### 1. 关键字段与记账函数 `record_wakee()`

`struct task_struct` 中维护了 3 个标量字段用于记录唤醒目标切换情况（[sched.h](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/include/linux/sched.h#L844-L846)）：
- `wakee_flips`：唤醒对象切换次数计数器；
- `wakee_flip_decay_ts`：上次衰减时间戳（jiffies）；
- `last_wakee`：上一次被 `current` 唤醒的任务指针。

每次在 `select_task_rq_fair()` 中发生 `WF_TTWU` 唤醒时（[fair.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/fair.c#L8587)），先调用 `record_wakee(p)`（[fair.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/fair.c#L7280-L7295)）：

```c
static void record_wakee(struct task_struct *p)
{
	/*
	 * Only decay a single time; tasks that have less then 1 wakeup per
	 * jiffy will not have built up many flips.
	 */
	if (time_after(jiffies, current->wakee_flip_decay_ts + HZ)) {
		current->wakee_flips >>= 1;
		current->wakee_flip_decay_ts = jiffies;
	}

	if (current->last_wakee != p) {
		current->last_wakee = p;
		current->wakee_flips++;
	}
}
```

- 仅当本次唤醒目标 `p != current->last_wakee` 时，`wakee_flips` 才加 1。
- 每经过 1 秒（`HZ`），右移一位衰减一半（`>>= 1`）。若每秒产生 $R$ 次切换，按等比级数 $\sum_{k=0}^{\infty} R/2^k = 2R$，稳态值约为**每秒切换次数的 2 倍**。

### 2. 判定函数 `wake_wide()`

紧随其后是 `wake_wide(p)`（[fair.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/fair.c#L7314-L7325)）：

```c
static int wake_wide(struct task_struct *p)
{
	unsigned int master = current->wakee_flips;
	unsigned int slave = p->wakee_flips;
	int factor = __this_cpu_read(sd_llc_size);

	if (master < slave)
		swap(master, slave);
	if (slave < factor || master < slave * factor)
		return 0;
	return 1;
}
```

### 3. 在 `select_task_rq_fair()` 中如何影响选核路径

调用与分支逻辑位于 `select_task_rq_fair()`（[fair.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/fair.c#L8586-L8638)）：

```c
	if (wake_flags & WF_TTWU) {
		record_wakee(p);

		if ((wake_flags & WF_CURRENT_CPU) &&
		    cpumask_test_cpu(cpu, p->cpus_ptr))
			return cpu;

		if (!is_rd_overutilized(this_rq()->rd)) {
			new_cpu = find_energy_efficient_cpu(p, prev_cpu);
			if (new_cpu >= 0)
				return new_cpu;
			new_cpu = prev_cpu;
		}

		want_affine = !wake_wide(p) && cpumask_test_cpu(cpu, p->cpus_ptr);
	}
```

路径分化如下：
- **前置短路（EAS 场景）**：如果启用了能效调度且当前 root domain 未过载（`!is_rd_overutilized()`），`find_energy_efficient_cpu()` 会直接选核并返回，根本走不到 `wake_wide()`。
- **`wake_wide(p) == 0`（允许亲和拉拢，`want_affine = 1`）**：
  在包含 `cpu` 和 `prev_cpu` 且带 `SD_WAKE_AFFINE` 标志的调度域上调用 `wake_affine(tmp, p, cpu, prev_cpu, sync)`，评估是否将 `new_cpu` 设为 `this_cpu`（waker 所在核），再进入 `select_idle_sibling(p, prev_cpu, new_cpu)`。
- **`wake_wide(p) == 1`（禁止亲和拉拢，`want_affine = 0`）**：
  **跳过 `wake_affine()`**：
  - 在默认内核拓扑下，`SD_BALANCE_WAKE` 未开启（[topology.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/topology.c#L1678) 中的 `0*SD_BALANCE_WAKE`），因此 `for_each_domain` 直接 `break`，`new_cpu` 维持为 `prev_cpu`，随后走 fast path `select_idle_sibling(p, prev_cpu, prev_cpu)`——即留在 `prev_cpu` 原地及其所属 LLC 内找空闲核，不再往 waker 所在 LLC 拉拢。
  - 若某些调度域显式配置了 `SD_BALANCE_WAKE`，则会记录 `sd` 并走 slow path `sched_balance_find_dst_cpu()` 在更大域内找最空闲的核铺开。

---

## 三、核心公式拆解：`if (slave < factor || master < slave * factor)`

### 1. 移项还原数学原式

把返回 `1`（触发打散、禁止拉拢）的条件取反并移项：

$$\text{wake\_wide() 返回 } 1 \iff \underbrace{\text{slave} \ge \text{factor}}_{\text{条件 1（门槛过滤）}} \quad \text{且} \quad \underbrace{\frac{\text{master}}{\text{slave}} \ge \text{factor}}_{\text{条件 2（核心判据）}}$$

源码写成乘法 `master < slave * factor`，纯粹是为了**在唤醒热路径上避免整数除法指令**（同时天然规避 `slave == 0` 除零），而不是在算“某容量乘以某核数”。

### 2. 量纲辨析与“为什么不能按 Cache 容量理解”

先看清各变量的物理单位：
- `master`、`slave`：单位是**切换频率**（单位时间内的 `wakee_flips` 次数），**不是**去重后的任务个数，也不是缓存大小；
- `factor`（`sd_llc_size`）：单位是**当前 LLC 域内的逻辑 CPU 核数**。

两个条件的物理含义：
1. **条件 2（核心判据）：$\frac{\text{master}}{\text{slave}} \ge \text{sd\_llc\_size}$**
   设想 1 个分发者（`master`）与 $N$ 个工人（`slave`）协作：每个工人自身以频率 $f_{\text{slave}}$ 切换唤醒对象，分发者服务 $N$ 个工人，其切换频率约为 $f_{\text{master}} \approx N \cdot f_{\text{slave}}$。于是：
   $$\frac{f_{\text{master}}}{f_{\text{slave}}} \approx N \quad (\text{频率} \div \text{频率} = \text{无量纲的估算伙伴倍率 } N)$$
   拿估算出的伙伴数 $N$ 与 `sd_llc_size` 对表：一旦超过单 LLC 的核数，继续拉进同一 LLC 就会引发严重的 **CPU 核争抢与排队**。
2. **条件 1（热度与非单偶门槛）：$\text{slave} \ge \text{sd\_llc\_size}$**
   - 确认较慢一方自身也足够“热”且并非只和单一对象通信；如果 `slave` 只有 0 或 1，哪怕 `master / slave` 比值很大，也可能只是小规模高频通信（如 1:2 乒乓），不应轻率放弃缓存亲和；
   - 以 `sd_llc_size` 作为自适应门槛，LLC 越宽（核越多），容忍拉拢的余地越大。
3. **澄清 Cache 误区**：
   **不能**将该条件理解为“单个 CPU Cache 能承受 `slave * factor` 的交互规模”。公式里没有任何 L1/L2/L3 容量参数（KB/MB）或缓存行驱逐率；它真正权衡的是：**保 LLC 共享缓存命中（Cache Affinity）的收益** vs **超过 `sd_llc_size` 个活跃任务挤爆同一 LLC 内 CPU 核（CPU Contention）的代价**。

### 3. 历史提交溯源（Git 考古实证）

在 `linux-lab/kernel/hist-003-bad` 仓库历史中可以看到 `wake_wide()` 的三次关键演进：
1. **`62470419e993`**（2013，Michael Wang，*sched: Implement smarter wake-affine logic*）：
   发现无条件 `wake_affine` 虽能提升 `hackbench` 约 15%，但会导致 12 核 `pgbench` 吞吐暴跌最多 50%。引入 `wakee_flips` 与 `wake_wide()` 后，当并发 clients 超过核数（16/24/32 clients）时及时停止拉拢，`pgbench` 吞吐回升 **+20% ~ +40%**。
2. **`7d9ffa896148`**（*sched: Micro-optimize the smart wake-affine logic*）：
   将标尺 `factor` 从 NUMA 节点核数 `nr_cpus_node()` 细化为更贴合共享缓存边界的 `sd_llc_size`。
3. **`63b0e9edceec`**（2015，Mike Galbraith，*sched/fair: Beef up wake_wide()*）：
   引入 `swap(master, slave)` 实现对称判断——无论此时是“多伙伴大忙人唤醒从属任务”，还是“从属任务反过来唤醒大忙人”（例如 1:N 调度器场景），只要双方符合条件都能触发打散。

---

## 四、负载均衡视角：单 LLC vs 多 LLC，以及是否代表“当前 CPU 更忙”？

### 1. 常见误解澄清：`wake_wide()` 不等于“当前 CPU 负载高于其他 CPU”

`wake_wide()` **完全不读取任何实时 CPU 负载指标**（不看 `nr_running`，也不看 `util_avg` / `load_avg`）。它是一个基于任务交互拓扑的**前瞻性防扎堆开关**，而非实时负载探针：
- **高 flip 但低 CPU 负载**：一个分发器每秒高速轮流唤醒上百个只运行数微秒即睡眠的任务，`wake_wide()` 可返回 `1`，但各 CPU 实际利用率都很低。
- **高 CPU 负载但 `wake_wide() == 0`**：某核上堆满十几个互不唤醒的纯计算死循环任务，该核负载极高，但 `wakee_flips == 0`，`wake_wide()` 仍返回 `0`。

真正对比 `this_cpu` 与 `prev_cpu` 实时负载轻重的是下一关 **`wake_affine_weight()`**（比较 `this_eff_load` 与 `prev_eff_load`，[fair.c](file:///data/zyh/AI-Knowbase/linux-lab/kernel/hist-003-bad/kernel/sched/fair.c#L7367-L7407)），以及周期性负载均衡。

### 2. 多 LLC vs 单 LLC（如 16 核单 LLC）下的实际效果

| 维度 | 多 LLC / 多 NUMA（如 2×16 核，主战场） | 单 LLC（如 1×16 核） |
| :--- | :--- | :--- |
| **`wake_wide() == 1` 的信号含义** | 协作伙伴规模 > 单 LLC 核数（16），再拉拢就会**挤爆本 LLC** | 协作伙伴规模 > 整机核数（16），**整机已处高并发竞争态** |
| **`select_idle_sibling()` 行为** | `target` 保持 `prev_cpu`，**阻止把远端 LLC 的任务吸进本 LLC**，避免本 LLC 核爆/缓存抖动而其他 LLC 闲置 | 16 核全在同一个 `sd_llc` 内。有空闲核时差异微弱；**全核满载时**阻止退回 `this_cpu` 造成单核热点排队，让任务各回 `prev_cpu` |
| **与负载均衡的关系** | 防止 `wake_affine()` 不断把刚被负载均衡迁出的任务重新吸回本 LLC（避免拉锯） | 防止 `WF_SYNC` 等机制把多个 wakee 叠到 waker 的单核上 |

---

## 五、边界推演与已知盲区（假阳性 & 假阴性）

受限于热路径 `O(1)` 开销，`record_wakee()` 只用 3 个标量字段统计“换人频率”，**无法统计“去重后的真实唤醒对象个数”**。这决定了 `wake_wide()` 在数学上存在明确的边界行为（下表以 `sd_llc_size = 16` 为例）：

| 拓扑场景 | 真实线程数 | `master` | `slave` | `wake_wide()` 返回 | 性质与系统影响 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **1. 纯 `1:2` 高频交替**（1 waker 轮唤 E1/E2，E1/E2 只唤 waker） | 3 | `100,000` | `0~1` | **`0`**（放行亲和） | **正确过滤**：第一道防线 `slave < factor` 挡住，保留缓存红利 |
| **2. 对称 `2:2` 高频互唤醒**（W1/W2 与 E1/E2 两两互唤） | 4 | `100,000` | `100,000` | **`0`**（放行亲和） | **正确过滤**：第二道防线 `master / slave ≈ 1 < 16` 约分消去公共高频因子 |
| **3. 非对称极高频小规模**（W 每秒 10 万次轮唤 E1/E2；E1 每秒 100 次轮唤 W 与日志线程 L） | 4 | `200,000` | `200` | **`1`**（打散） | **真·假阳性**：`slave >= 16` 且 `200,000 >= 200*16`。代价可控：只放弃 `wake_affine` 向 `this_cpu` 拉拢，退回 `prev_cpu` 所在 LLC 找空闲核，不破坏正确性 |
| **4. 纯 `1:64` 大扇出**（W 唤醒 64 工人，工人只唤 W；即 `master >= factor && slave < factor`） | 65 | `100,000` | `0~1` | **`0`**（放行） | **已知假阴性（变相超载盲区）**：与场景 1 在 `wakee_flips` 上数学不可区分；由后置的 `wake_affine_idle()`、`wake_affine_weight()` 与周期性负载均衡兜底防过载 |
| **5. 对称大 `M:N`**（如 `32:32` 均匀互唤醒） | 64 | `100,000` | `100,000` | **`0`**（放行） | **已知假阴性**：比值 ≈ 1 被约分消掉，同样交由 `wake_affine()` 实时负载比较与周期性负载均衡兜底 |

> **工程权衡原则**：在热路径无法精确去重计数的约束下，`wake_wide()` 选择**防误杀优先于防漏杀**——宁可放过“纯单偶 1:N”（交由 `wake_affine()` 实时负载判断和周期性负载均衡兜底），也绝不误伤广泛存在的 1:2 / 1:k 高频生产-消费场景。
