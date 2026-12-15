# Thread 节选 — `aa3ee4f0b754`（wake_up_sync vs DELAYED_DEQUEUE）

> 完整原文：`tmp/proc-sched-mgmt/ch8/code_archaeology/wake_affine_idle/lore_threads/20250303105241.17251-2-xuewen.yan@unisoc.md`
> 线程：11 封有效邮件；RFC PATCH V2 0/3，v1→v2 增加了 helper 与 cover letter。
> 本题只取 series 的 **patch 1**（wake_affine_idle）；patch 2/3 在 thread 里未被完全接受。

---

## 1. 问题陈述（patch 1 的 changelog）

> Delayed dequeued feature keeps a sleeping task enqueued until its lag has elapsed.
> As a result, it stays also visible in rq->nr_running.
> So when in wake_affine_idle(), we should use the real running-tasks in rq to check
> whether we should place the wake-up task to current cpu.
> On the other hand, add a helper function to return the nr-delayed.
>
> Fixes: 152e11f6df29 ("sched/fair: Implement delayed dequeue")

patch 1 的核心：

```c
static inline unsigned int cfs_h_nr_delayed(struct rq *rq)
{
	return (rq->cfs.h_nr_queued - rq->cfs.h_nr_runnable);
}

/* wake_affine_idle() */
-	if (sync && cpu_rq(this_cpu)->nr_running == 1)
-		return this_cpu;
+	if (sync) {
+		struct rq *rq = cpu_rq(this_cpu);
+
+		if ((rq->nr_running - cfs_h_nr_delayed(rq)) == 1)
+			return this_cpu;
+	}
```

## 2. 关键 review（判断力教材）

### Vincent（2025-03-05）：patch 1 成立，patch 2/3 存疑

> Patch 1 makes sense for me but I'm less convinced by patch 2 and 3. As Peter also
> mentioned, the state where cpu_rq(cpu)->nr_running == cfs_h_nr_delayed(cpu_rq(cpu))
> is really transient as they will be picked as soon as the last runnable task will
> be dequeued

### Xuewen（2025-03-06）：接受质疑

> based on your and Peter's explanation, it seems that patch2 and patch3 might not
> have any significant impact at the moment. I will also test patch2 and patch3 later.

**结论**：本题只要求 patch 1；patch 2（yield）和 patch 3（ttwu_queue_cond）是 PARKING，
不是“漏掉的修复”。

## 3. 定量证据（Tianchen Ding，2025-03-19）

> We noticed that your patch can fix a regression introduced by DELAY_DEQUEUE in
> lmbench lat_ctx.
>
> `./lat_ctx -P $(nproc) 96` on Intel SPR 192 CPUs (smaller is better):
>
> ```text
> DELAY_DEQUEUE                 9.71
> NO_DELAY_DEQUEUE              4.02
> DELAY_DEQUEUE + this_patch    3.86
> ```
>
> aarch64 128 CPUs:
>
> ```text
> DELAY_DEQUEUE                 14.82
> NO_DELAY_DEQUEUE               5.62
> DELAY_DEQUEUE + this_patch     4.66
> ```
>
> We found the lmbench lat_ctx regression when enabling DELAY_DEQUEUE, with
> cpu-migrations increasing more than 100 times, higher nr_wakeups_migrate,
> nr_wakeups_remote, nr_wakeups_affine, nr_wakeups_affine_attempts and lower
> nr_wakeups_local.
>
> We think this benchmark prefers waker and wakee staying on the same cpu, but WA_IDLE
> failed to reach this due to sched_delay noise. So your patch does fix it.
>
> Reviewed-and-tested-by: Tianchen Ding <dtcccc@linux.alibaba.com>

## 4. 合并

- Vincent：`Reviewed-by: Vincent Guittot <vincent.guittot@linaro.org>`（2025-03-19）
- 后续：Xuewen 在 2025-05-20 追问是否合入；最终 fix 为 `aa3ee4f0b754`。

---

## 5. 读 thread 时重点看什么

1. **patch 1 只改 sync 路径**：为什么不是全局改 `nr_running`？
2. **`cfs_h_nr_delayed` 的定义**：`h_nr_queued - h_nr_runnable` 与 `task_is_runnable()` 的关系。
3. **patch 2/3 为什么没进**：延迟任务很快会被 pick 补摘，`yield` / `ttwu_queue_cond` 的窗口太短；
   这是“看到计数不对就到处改”的反例。
4. **review 的节奏**：v1 没有 helper，v2 增加 helper；作者先提 3 个 patch，最后只保留 1 个。
