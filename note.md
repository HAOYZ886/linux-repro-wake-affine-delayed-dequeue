---
title: Linux - 深入分析：Waker同步唤醒Wakee，但因DELAYED_DEQUEUE被迁移到别的CPU运行
date: 2026-12-07
updated: 2026-12-07
tags: 
	- Linux
	- Kernel
	- schedule
categories: 
	- 原理及实现
---

# 事件起因
在 2025-03-03 ，Xuewen Yan 发送了一组补丁，其中一个补丁修复了：因 DELAYED_DEQUEUE 导致 waker 通过 wake_up_sync 唤醒 wakee 时，wakee 仍被迁移到其它 CPU 运行，而非列入 waker 所处的 CPU 的就绪队列。以下是相关提交信息：
```
[RFC PATCH V2 1/3] sched/fair: Fixup-wake_up_sync-vs-DELAYED_DEQUEUE

Delayed dequeued feature keeps a sleeping task enqueued until its
lag has elapsed. As a result, it stays also visible in rq->nr_running.
So when in wake_affine_idle(), we should use the real running-tasks
in rq to check whether we should place the wake-up task to
current cpu.
On the other hand, add a helper function to return the nr-delayed.

Fixes: 152e11f6df29 ("sched/fair: Implement delayed dequeue")
```

> 完整信息在本仓库的 thread.md

随后，在对应的线程邮件中，Tianchen Ding 在 2025-03-19 的 thread 里报告：打开 `DELAY_DEQUEUE` 后，
`lmbench lat_ctx` 出现回归（越小越好）：
```text
Intel SPR 192 CPUs:   DELAY_DEQUEUE 9.71 ｜ NO_DELAY_DEQUEUE 4.02 ｜ DELAY_DEQUEUE + fix 3.86
aarch64 128 CPUs:     DELAY_DEQUEUE 14.82 ｜ NO_DELAY_DEQUEUE 5.62 ｜ DELAY_DEQUEUE + fix 4.66
```

伴随的计数器变化：`nr_wakeups_migrate`、`nr_wakeups_remote`、`nr_wakeups_affine`、
`nr_wakeups_affine_attempts` 升高，`nr_wakeups_local` 降低；CPU migrations 增加 100 倍以上。
报告人的判断是：这个 benchmark 希望 waker 和 wakee 留在同一个 CPU，但某个 wake-affinity
判断没有把“延迟出队”的任务排除掉。

最终维护者仅接纳了这组补丁的 patch1 。

# 亲自复现
基于以上事件起因，现在需要复现 Tianchen Ding 报告的情况，才能知晓具体的问题所在。

## 复现测试
本文档所涉及的源码和配置都在这个仓库：

实验环境：qemu-X86 + Linux-6.14.0-g676e8cf70cb0（配置单在本仓库的 linux/.config ）

本次复现需要两个应用程序 `sync_wakeup_bench` 和 `delay_sleeper` ，作用：
* `sync_wakeup_bench` ：父进程 fork 子进程，父进程固定在 CPU2 ，子进程可在 CPU2 和 CPU3 运行。使用匿名管道，父进程写，子进程读，用于触发 wake_up_sync 机制。在正式测试时，子进程必须先在 CPU3 运行，且读管道，但因管道为空导致陷入睡眠；而父进程一直在等待，直到子进程转到在 CPU3 运行后，写管道，完成后通过 wake_up_sync 机制唤醒子进程。唤醒完成后就查看子进程是否在 CPU2（即与 Waker 同一个 CPU ），是则 local 计数增加，否则 remote 计数增加。
* `delay_sleeper` ：在指定的 CPU 进行忙等待一段时间，随后定时睡眠。

这两个应用程序是相辅相成的，先运行 `delay_sleeper` ，且指定在 CPU2 运行，随后运行 `sync_wakeup_bench` ，然后查看运行结果。
> 注意：`sync_wakeup_bench` 和 `delay_sleeper` 的调度策略都为 SCHED_NORMAL ，nice 值一致。

在该仓库的目录 repro/ 中找到对应的可执行文件，在 QMEU-X86 + Linux-6.14.0-g676e8cf70cb0 中运行。
> 也可以在该仓库中找到同名的 .c 源码 ，使用命令编译 `gcc -O2 -static -pthread -o ...` 。

另外，在本仓库中有 repro/trace.sh ，可一键执行，运行多种场景来观测。把 `sync_wakeup_bench` 和 `delay_sleeper` 放在与 trace.sh 同一个目录，然后直接运行 `./trace.sh` 即可。
`trace.sh` 还有让环境测试更加稳定的必要机制，在运行 `sync_wakeup_bench` 和 `delay_sleeper` 的同时，做了以下动作：
* 把除了 CPU2 和 CPU3 ，其它核都运行 2 个 任务 `while :; do :; done` ，目的是把调度域 root_domain 强行压成 `overutilized`，绕过 EAS，直奔 wake_affine() 。
* 在 CPU3 运行一个 nice19 的 Fair 任务 `while :; do :; done` ，目的是防止 newidle_balance 把 `sync_wakeup_bench` 子进程 Pull 到 CPU3 运行。 

还有，在本仓库的 repro/out ，内有多种运行结果，本文档会根据这些结果进行解读。

在仓库的 repro/trace.sh ，指定 `delay_sleeper` 运行在 CPU2 ，忙等待 1ms ，计时睡眠 10ms ，即：
```bash
./delay_sleeper 2 1000 10000
```

执行完成 `trace.sh` 后，运行结果已经在仓库 repro/out/out-bad-burn-1000-sleep-10000/ 。分别打开在该目录内的 on-nosleeper-1.bench 、off-sleeper-1.bench 和 on-sleeper-1.bench 。
先看 on-nosleeper-1.bench 的结果（未运行 `delay_sleeper` ，但开启 `DELAY_DEQUEUE` ）：
```bash
sync_wakeup waker_cpu=2 other_cpu=3 iters=10000 local=9999 remote=1 local_pct=100.0 p50_us=16.4 p99_us=17.2 max_us=975.8
```
由此可知 Waker 和 Wakee 都在 CPU2 运行。

然后看 off-sleeper-1.bench 的结果（关闭了 `DELAY_DEQUEUE` 后测试的记录）：
```bash
sync_wakeup waker_cpu=2 other_cpu=3 iters=10000 local=9867 remote=133 local_pct=98.7 p50_us=14.4 p99_us=976.6 max_us=988.9
```

最后看 on-sleeper-1.bench 的结果（开启了 `DELAY_DEQUEUE` 后测试的记录）：
```bash
sync_wakeup waker_cpu=2 other_cpu=3 iters=10000 local=9481 remote=519 local_pct=94.8 p50_us=14.9 p99_us=976.7 max_us=986.9
```
主要看 local_pct 项，由此可知关闭 `DELAY_DEQUEUE` 后的 local% 比开启后的高 3.9% 。

* 结合 off-sleeper-2.bench 和 off-sleeper-3.bench 的 local_pct 项，其 off-sleeper 的 local% 均值是 98.7% ；
* 结合 on-sleeper-2.bench 和 on-sleeper-3.bench 的 local_pct 项，其 on-sleeper 的 local% 均值约等于 92.6% ；

off-sleeper 和 on-sleeper 的均值之差为 6.1% 。

# 问题定位
## 匿名管道的读者和写者之间的同步
`sync_wakeup_bench` 的父进程与子进程使用匿名管道通信，父进程等子进程转到 CPU3 运行，并且因读管道而陷入睡眠（管道为空）之后，向管道写入数据，并唤醒子进程。
先看子进程的读管道操作，其核心函数是 anon_pipe_read() ，以下仅贴出相关的代码执行路径和睡眠操作：
```c
static ssize_t
anon_pipe_read(struct kiocb *iocb, struct iov_iter *to)
{
	size_t total_len = iov_iter_count(to);
	struct file *filp = iocb->ki_filp;
	struct pipe_inode_info *pipe = filp->private_data;
	...
	ssize_t ret;

	/* Null read succeeds. */
	if (unlikely(total_len == 0))
		return 0;

	ret = 0;
	mutex_lock(&pipe->mutex);

	...
	for (;;) {
		/* Read ->head with a barrier vs post_one_notification() */
		unsigned int head = smp_load_acquire(&pipe->head);
		unsigned int tail = pipe->tail;

#ifdef CONFIG_WATCH_QUEUE
		...
#endif

		if (!pipe_empty(head, tail)) {
			/* 读管道操作 */
		}

		...
	
		/* 默认会指定睡眠等待 Writer 往管道写数据 */
		if ((filp->f_flags & O_NONBLOCK) ||
		    (iocb->ki_flags & IOCB_NOWAIT)) {
			ret = -EAGAIN;
			break;
		}
		mutex_unlock(&pipe->mutex);
		/*
		 * We only get here if we didn't actually read anything.
		 * ...
		 */
		if (wait_event_interruptible_exclusive(pipe->rd_wait, pipe_readable(pipe)) < 0)
			return -ERESTARTSYS;

		...
		mutex_lock(&pipe->mutex);
	}
	...
	mutex_unlock(&pipe->mutex);

	...
	return ret;
}
```
宏 wait_event_interruptible_exclusive() 的核心是 ___wait_event() ：
```c
#define __wait_event_interruptible_exclusive(wq, condition)			\
	___wait_event(wq, condition, TASK_INTERRUPTIBLE, 1, 0,			\
		      schedule())
```
以下是 ___wait_event() 的实现：
```c
#define ___wait_event(wq_head, condition, state, exclusive, ret, cmd)		\
({										\
	__label__ __out;							\
	struct wait_queue_entry __wq_entry;					\
	long __ret = ret;	/* explicit shadow */				\
										\
	init_wait_entry(&__wq_entry, exclusive ? WQ_FLAG_EXCLUSIVE : 0);	\
	for (;;) {								\
		long __int = prepare_to_wait_event(&wq_head, &__wq_entry, state);\
										\
		if (condition)							\
			break;							\
										\
		if (___wait_is_interruptible(state) && __int) {			\
			__ret = __int;						\
			goto __out;						\
		}								\
										\
		cmd;								\
										\
		if (condition)							\
			break;							\
	}									\
	finish_wait(&wq_head, &__wq_entry);					\
__out:	__ret;									\
})
```
其中 init_wait_entry() 的实现是，注意 flags 参数已为 `WQ_FLAG_EXCLUSIVE` ：
```c
void init_wait_entry(struct wait_queue_entry *wq_entry, int flags)
{
	wq_entry->flags = flags;
	wq_entry->private = current;
	wq_entry->func = autoremove_wake_function;
	INIT_LIST_HEAD(&wq_entry->entry);
}
```

---

父进程的写管道操作，其核心函数是 anon_pipe_read() ，以下仅贴出相关的代码执行路径和睡眠操作：
```c
static ssize_t
anon_pipe_write(struct kiocb *iocb, struct iov_iter *from)
{
	struct file *filp = iocb->ki_filp;
	struct pipe_inode_info *pipe = filp->private_data;
	unsigned int head;
	ssize_t ret = 0;
	size_t total_len = iov_iter_count(from);
	ssize_t chars;
	bool was_empty = false;

	...

	/* Null write succeeds. */
	if (unlikely(total_len == 0))
		return 0;

	mutex_lock(&pipe->mutex);

	...

	head = pipe->head;
	was_empty = pipe_empty(head, pipe->tail);
	chars = total_len & (PAGE_SIZE-1);
	if (chars && !was_empty) {
		...
	}

	for (;;) {
		...

		head = pipe->head;
		if (!pipe_full(head, pipe->tail, pipe->max_usage)) {
			/* 写管道操作 */
		}

		...

		mutex_unlock(&pipe->mutex);
		if (was_empty)
			wake_up_interruptible_sync_poll(&pipe->rd_wait, EPOLLIN | EPOLLRDNORM);
		...
		mutex_lock(&pipe->mutex);
		was_empty = pipe_is_empty(pipe);
		...
	}
out:
	...
	mutex_unlock(&pipe->mutex);

	/*
	 * If we do do a wakeup event, we do a 'sync' wakeup, because we
	 * want the reader to start processing things asap, rather than
	 * leave the data pending.
	 * ...
	 */
	if (was_empty || pipe->poll_usage)
		wake_up_interruptible_sync_poll(&pipe->rd_wait, EPOLLIN | EPOLLRDNORM);
	...
	return ret;
}
```
以下是 wake_up_interruptible_sync_poll() 的实现：
```c
#define wake_up_interruptible_sync_poll(x, m)					\
	__wake_up_sync_key((x), TASK_INTERRUPTIBLE, poll_to_key(m))

void __wake_up_sync_key(struct wait_queue_head *wq_head, unsigned int mode,
			void *key)
{
	...
	__wake_up_common_lock(wq_head, mode, 1, WF_SYNC, key);
}
```
注意 __wake_up_common_lock() 的实参 `WF_SYNC` ，已说明是可在 Waker 所在的 CPU 唤醒并运行。以下是 __wake_up_common_lock() 的实现：
```c
static int __wake_up_common_lock(struct wait_queue_head *wq_head, unsigned int mode,
			int nr_exclusive, int wake_flags, void *key)
{
	unsigned long flags;
	int remaining;

	spin_lock_irqsave(&wq_head->lock, flags);
	remaining = __wake_up_common(wq_head, mode, nr_exclusive, wake_flags,
			key);
	spin_unlock_irqrestore(&wq_head->lock, flags);

	return nr_exclusive - remaining;
}
```
以下是 __wake_up_common() 的实现：
```c
static int __wake_up_common(struct wait_queue_head *wq_head, unsigned int mode,
			int nr_exclusive, int wake_flags, void *key)
{
	wait_queue_entry_t *curr, *next;

	lockdep_assert_held(&wq_head->lock);

	curr = list_first_entry(&wq_head->head, wait_queue_entry_t, entry);

	if (&curr->entry == &wq_head->head)
		return nr_exclusive;

	list_for_each_entry_safe_from(curr, next, &wq_head->head, entry) {
		unsigned flags = curr->flags;
		int ret;

		ret = curr->func(curr, mode, wake_flags, key);
		if (ret < 0)
			break;
		if (ret && (flags & WQ_FLAG_EXCLUSIVE) && !--nr_exclusive)
			break;
	}

	return nr_exclusive;
}
```
`curr->func()` 对应 autoremove_wake_function() ：
```c
int autoremove_wake_function(struct wait_queue_entry *wq_entry, unsigned mode, int sync, void *key)
{
	int ret = default_wake_function(wq_entry, mode, sync, key);

	if (ret)
		list_del_init_careful(&wq_entry->entry);

	return ret;
}
```
default_wake_function() 的实现如下：
```c
int default_wake_function(wait_queue_entry_t *curr, unsigned mode, int wake_flags,
			  void *key)
{
	WARN_ON_ONCE(wake_flags & ~(WF_SYNC|WF_CURRENT_CPU));
	return try_to_wake_up(curr->private, mode, wake_flags);
}
EXPORT_SYMBOL(default_wake_function);
```

## 根据复现场景走try_to_wake_up()
try_to_wake_up() 按当前的执行路径，则：
```c
int try_to_wake_up(struct task_struct *p, unsigned int state, int wake_flags)
{
	guard(preempt)();
	int cpu, success = 0;

	wake_flags |= WF_TTWU;

	...

	scoped_guard (raw_spinlock_irqsave, &p->pi_lock) {
		smp_mb__after_spinlock();
		...

		trace_sched_waking(p);

		...

#ifdef CONFIG_SMP
		
		smp_acquire__after_ctrl_dep();

		WRITE_ONCE(p->__state, TASK_WAKING);

		...

		cpu = select_task_rq(p, p->wake_cpu, &wake_flags);
		if (task_cpu(p) != cpu) {
			...

			wake_flags |= WF_MIGRATED;
			psi_ttwu_dequeue(p);
			set_task_cpu(p, cpu);
		}
#else
		cpu = task_cpu(p);
#endif /* CONFIG_SMP */

		ttwu_queue(p, cpu, wake_flags);
	}
out:
	if (success)
		ttwu_stat(p, task_cpu(p), wake_flags);

	return success;
}
```
把目光专注在 select_task_rq() ，该函数的功能是给 wakee 找到目标 CPU 来作为唤醒目的地：
```c
static inline
int select_task_rq(struct task_struct *p, int cpu, int *wake_flags)
{
	lockdep_assert_held(&p->pi_lock);

	if (p->nr_cpus_allowed > 1 && !is_migration_disabled(p)) {
		cpu = p->sched_class->select_task_rq(p, cpu, *wake_flags);
		*wake_flags |= WF_RQ_SELECTED;
	} else {
		...
	}

	...

	return cpu;
}
```
子进程的调度策略为 SCHED_NORMAL ，所以回调 `->select_task_rq()` 是 select_task_rq_fair() ，仅列出相关的执行路径：
```c
static int
select_task_rq_fair(struct task_struct *p, int prev_cpu, int wake_flags)
{
	int sync = (wake_flags & WF_SYNC) && !(current->flags & PF_EXITING);
	struct sched_domain *tmp, *sd = NULL;
	int cpu = smp_processor_id();
	int new_cpu = prev_cpu;
	int want_affine = 0;
	/* SD_flags and WF_flags share the first nibble */
	...

	/*
	 * required for stable ->cpus_allowed
	 */
	lockdep_assert_held(&p->pi_lock);
	if (wake_flags & WF_TTWU) {
		record_wakee(p);

		/* 跳过该条件判断，因为 trace.sh 内的机制让它一直不成立 */
		if (!is_rd_overutilized(this_rq()->rd)) {
			...
		}
	
		want_affine = !wake_wide(p) && cpumask_test_cpu(cpu, p->cpus_ptr);
	}

	rcu_read_lock();
	for_each_domain(cpu, tmp) {
		/*
		 * If both 'cpu' and 'prev_cpu' are part of this domain,
		 * cpu is a valid SD_WAKE_AFFINE target.
		 */
		if (want_affine && (tmp->flags & SD_WAKE_AFFINE) &&
		    cpumask_test_cpu(prev_cpu, sched_domain_span(tmp))) {
			if (cpu != prev_cpu)
				new_cpu = wake_affine(tmp, p, cpu, prev_cpu, sync);

			sd = NULL; /* Prefer wake_affine over balance flags */
			break;
		}

		...
	}

	... else if (wake_flags & WF_TTWU) { /* XXX always ? */
		/* Fast path */
		new_cpu = select_idle_sibling(p, prev_cpu, new_cpu);
	}
	rcu_read_unlock();

	return new_cpu;
}
```
根据复现情况，该函数的核心是 wake_affine() 。想执行该函数需要满足以下条件：
1. 与缓存亲和性和负载均衡之间权衡有关，运行 Waker 的 CPU ，其对应的 LLC 域（Last-Level Cache），其逻辑 CPU 数量能容纳 Waker/Wakee 活跃交互的频率（对应 wake_wide() ）。
2. 运行 Waker 的 CPU 是 Wakee 的可运行 CPU 的位图内。
3. 运行 Waker 的 CPU 所在的调度域，允许 Wakee 唤醒在运行 Waker 的 CPU 。即调度域的 `->flags` 含有 `SD_WAKE_AFFINE` 。
4. 运行 Waker 的 CPU 所在的调度域，其内部也含有 Wakee 睡眠前执行的 CPU 。
5. Wakee 睡眠前执行的 CPU ，目前还不是运行 Waker 的 CPU 。

> wake_wide() 依赖于 record_wakee() 和 LLC 域的逻辑 CPU 数量。
> * LLC = Last Level Cache（末级缓存），即 CPU 核心在访问主存（DRAM）之前的最后一层片上共享缓存。具体是哪一级缓存，取决于硬件微架构。比如带 L3 Cache 主流 x86 桌面 CPU ，LLC 通常是 L3 Cache ；比如 ARM 4 小核 + 2 大核的 SoC ，各自共享独立 L2 Cache ，无 L3 Cache ，LLC 是 L2 Cache ，且数量有 2 个。总得来说就是：LLC 按“缓存层级”划边界，用“逻辑 CPU 数量”量大小。
> * 而 record_wakee() 记录 Waker 唤醒不同 Wakee 的频率，每唤醒不同的 Wakee（指的是与当前记录的 Wakee 不一样），`wakee_filp` 计数 +1 。
> 
> 在 wake_wide() ，如果 **Waker** 唤醒不同 Wakee 的频率，以及 **Wakee** 作为 Waker 唤醒不同的 Wakee 的频率很高，且**唤醒频率较小**的一方高于 LLC 域逻辑 CPU 数量，以及**唤醒频率较大**的一方高于 LLC 域逻辑 CPU 数量的倍数，即在同一个 LCC 域内存在大规模 M:N 唤醒关系，导致 LLC 域内的 CPU 负载压力加大，缓存竞争激烈，而其它 LLC 域 的 CPU 却很“清闲”，与负载均衡形成拉锯。
> 更多详细内容，可在本仓库的 wake-wide-and-llc.md 查看。

结合复现例程的运行流程，来查看是否能满足调用 wake_affine() 的条件：
0. 环境：QEMU-X86 有 16 个 vCPU ，共用一个 L3 Cache ，仅有一个 LLC 域。
1. 在测试环境中，CPU2 和 CPU3 除系统线程和复现例程外无任何应用进程/线程运行，所以 Waker 和 Wakee 的 `wakee_flip` 总是小于 LLC 域的逻辑 CPU 数量。条件满足。
2. 父进程 Waker 运行在 CPU2 ，子进程 Wakee 的可运行 CPU 的位图内含有 CPU2 。条件满足。
3. CPU2 所在调度域的 `->flags` 含有 `SD_WAKE_AFFINE`（默认，且 QEMU-X86 配置不影响该标志）。
4. CPU2 所在的调度域，其内部也含有 CPU3 。
5. 子进程睡眠前在 CPU3 运行，不是 CPU2 。

然后看 wake_affine() 的实现，在目前的阶段中，着重看 wake_affine_idle() ：
```c
static int wake_affine(struct sched_domain *sd, struct task_struct *p,
		       int this_cpu, int prev_cpu, int sync)
{
	int target = nr_cpumask_bits;

	if (sched_feat(WA_IDLE))
		target = wake_affine_idle(this_cpu, prev_cpu, sync);

	if (sched_feat(WA_WEIGHT) && target == nr_cpumask_bits)
		target = wake_affine_weight(sd, p, this_cpu, prev_cpu, sync);

	schedstat_inc(p->stats.nr_wakeups_affine_attempts);
	if (target != this_cpu)
		return prev_cpu;

	schedstat_inc(sd->ttwu_move_affine);
	schedstat_inc(p->stats.nr_wakeups_affine);
	return target;
}
```
以下是 wake_affine_idle() 的实现：
```c
static int
wake_affine_idle(int this_cpu, int prev_cpu, int sync)
{
	/*
	 * If this_cpu is idle, it implies the wakeup is from interrupt
	 * context. Only allow the move if cache is shared. Otherwise an
	 * interrupt intensive workload could force all tasks onto one
	 * node depending on the IO topology or IRQ affinity settings.
	 *
	 * If the prev_cpu is idle and cache affine then avoid a migration.
	 * There is no guarantee that the cache hot data from an interrupt
	 * is more important than cache hot data on the prev_cpu and from
	 * a cpufreq perspective, it's better to have higher utilisation
	 * on one CPU.
	 */
	if (available_idle_cpu(this_cpu) && cpus_share_cache(this_cpu, prev_cpu))
		return available_idle_cpu(prev_cpu) ? prev_cpu : this_cpu;

	if (sync && cpu_rq(this_cpu)->nr_running == 1)
		return this_cpu;

	if (available_idle_cpu(prev_cpu))
		return prev_cpu;

	return nr_cpumask_bits;
}
```
现在结合复现例程来理解，`this_cpu` 对应 CPU2 ，该 CPU 并不处于 IDLE ，第一个条件判断跳过。到第二个条件判断，此时 `sync` 为 True ，假设：
* 在运行 `sync_wakeup_bench` 前，并没有执行 `delay_sleeper` ，则在测试过程中，该条件判断极大概率成立，让子进程在 CPU2 运行，结果参考 on-nosleeper-1.bench 。
* 在运行 `sync_wakeup_bench` 前，执行 `delay_sleeper` 。`delay_sleeper` 陷入睡眠时，如果检测到它的 lag < 0 ，即 entity_eligible() 返回 0 ，这时会根据 `DEQUEUE_DELAYED` 机制是否开启来决定后续的走向：
  * 如果开启，把它继续留在就绪队列，直到 lag >= 0 时，才把它移出就绪队列。在该情景来说，`cpu_rq(this_cpu)->nr_running` 大于 1 ，不会让子进程在 CPU2 运行，结果参考 on-sleeper-1.bench 。
  * 如果关闭，把它从就绪队列移出。在该情景来说，`cpu_rq(this_cpu)->nr_running` 等于 1 的概率比开启 `DEQUEUE_DELAYED` 的情景大，让子进程在 CPU2 结果参考 off-sleeper-1.bench。

当然，CPU2 可能会有其它内核线程/守护进程在就绪队列，这时第二个条件判断就不成立了。
最后轮到第三个条件判断，如果 CPU3 是空闲的，则子进程还是会在 CPU3 运行。但是在这次复现环境中，CPU3 一直在运行 nice19 忙循环等待任务，所以该条件判断仍不成立，则会调用 wake_affine_weight() 。
在 wake_affine_weight()，CPU2 扣掉 current_load 后仍带着 nice0（权重 1024）delayed_sleeper 的 `PELT load`，远高于 CPU3 上 nice19 任务的 `prev_eff_load` ，于是 wake_affine_weight() 返回 `nr_cpumask_bits` ，wake_affine() 才退回 prev_cpu（CPU3）。
最后调用 select_idle_sibling() ，在 CPU {2,3} 中找不到空闲核才保留该决定。

通过以上推理可知，问题点是出自于第二个条件判断。 `delay_sleeper` 在计时睡眠时（可中断睡眠），调用 dequeue_entity() ，因为它的 lag < 0 ，即队列运行的平均虚拟时间 V ，减去 `delay_sleeper` 的虚拟运行时间 vd ，其结果小于 0 。这表示已超出服务，则调用 set_delayed() ，设为 `sched_delayed` 为 True ，并且 `cfs_rq->h_nr_runnable--` ：
```c
static bool
dequeue_entity(struct cfs_rq *cfs_rq, struct sched_entity *se, int flags)
{
	bool sleep = flags & DEQUEUE_SLEEP;
	int action = UPDATE_TG;

	update_curr(cfs_rq);
	clear_buddies(cfs_rq, se);

	if (flags & DEQUEUE_DELAYED) {
		WARN_ON_ONCE(!se->sched_delayed);
	} else {
		bool delay = sleep;
		/*
		 * DELAY_DEQUEUE relies on spurious wakeups, special task
		 * states must not suffer spurious wakeups, excempt them.
		 */
		if (flags & DEQUEUE_SPECIAL)
			delay = false;

		WARN_ON_ONCE(delay && se->sched_delayed);

		if (sched_feat(DELAY_DEQUEUE) && delay &&
		    !entity_eligible(cfs_rq, se)) {
			update_load_avg(cfs_rq, se, 0);
			set_delayed(se);
			return false;
		}
	}

	...

	return true;
}
```
按流程来说，该函数的主要调用者是 __schedule() ，后续会调用 fair.c 的 put_prev_entity() ，把它加入到 cfs 就绪队列的红黑树 `tasks_timeline` 。

# 问题修复
所以说，注意到此时仍没有对 `cpu_rq(this_cpu)->nr_running` 和 `cfs_rq->h_nr_queued` 进行操作，但 cfs 的 `cfs_rq->h_nr_runnable` 递减了。把 `cfs_rq->h_nr_queued` 减去 `cfs_rq->h_nr_runnable` ，得出在 cfs 就绪队列的 delayed_sleep 任务的数量。把 `cpu_rq(this_cpu)->nr_running` 减去该数值，得出真正可调度的任务数量：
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
> 补丁文件在本仓库的：fix.patch 。

编译完成后重新测试，发现问题已修复，详情见本仓库的 repro/out/out-bad-fix-burn-1000-sleep-10000 记录。
on-sleeper-1.bench ：
```bash
sync_wakeup waker_cpu=2 other_cpu=3 iters=10000 local=9868 remote=132 local_pct=98.7 p50_us=21.0 p99_us=974.0 max_us=997.7
```

off-sleeper-1.bench ：
```bash
sync_wakeup waker_cpu=2 other_cpu=3 iters=10000 local=9863 remote=137 local_pct=98.6 p50_us=16.1 p99_us=971.3 max_us=990.8
```

# 汇总
根据原始 ftrace 数据做一个汇总，数据来源于：
> 原始 ftrace 文件过大，使用 `zstd` 命令压缩，解压命令：`zstd -d xxx-trace.zst`

* repro/out/out-bad-burn-1000-sleep-10000/off-sleeper-1-trace
* repro/out/out-bad-burn-1000-sleep-10000/on-sleeper-1-trace
* repro/out/out-bad-fix-burn-1000-sleep-10000/on-sleeper-1-trace

|实测指标（末尾 ~4.1s 窗口）	|坏树 off-sleeper-1	|坏树 on-sleeper-1（未修）	|坏树+patch on-sleeper-1（已修）|
|:--|--:|--:|--:|
|delayed_sleeper 触发 de_ret ret=-1 次数	|0	|54（全由 pick_task_fair 补摘）	|71（全由 pick_task_fair 补摘）|
|延迟窗口时长（中位数 / 最大）	|N/A	|2581 µs / 2993 µs	|599 µs / 1493 µs（缩短 4.3×）|
|窗口内 child sched_wakeup（CPU2 / CPU3）	|N/A	|0 / 158（100% 远端）	|141 / 0（100% 本地）|
|窗口外 child sched_wakeup（CPU2 / CPU3）	|3972 / 50（1.24% 远端）	|3920 / 53（1.33% 远端）	|3816 / 50（1.29% 远端）|

这组同 buffer 数据（如坏树 `on-sleeper-1-trace` 的 52.094106..52.096686、修后 `on-sleeper-1-trace` 的 65.133127..65.133190）直接锁死了“延迟窗口 ↔ 100% 远端迁移 ↔ 修复后窗口仍在但 100% 回到本地”的因果链。

# 问题扩展，为什么调整delay_sleeper的burn或sleep计时后，复现结果差异大？
有没有想过，为什么设 delay_sleeper 的参数 burn 为 1ms ，sleep 为 10ms 就能复现出问题？
做了大量的实验，其结果都在本仓库的 repro/out ，并把数据整理为表格：
| 实验目录 / 运行 | `burn / sleep` (µs) | `off-sleeper` 1/2/3 (均值) | `on-sleeper` 1/2/3 (均值) | `on − off` |
|---|---:|---:|---:|---:|
| `out-bad-burn-10000-sleep-10000` **(run1)** | 10000 / 10000 | **71.9%** | **70.0%** | −1.9pp |
| `out-bad-burn-10000-sleep-10000` **(run2)** | 10000 / 10000 | **68.2%（塌陷！）** | **71.3%（抬高！）** | **+3.1pp** |
| `out-bad-burn-10000-sleep-10000` **(run3)** | 10000 / 10000 | **69.6%** | **70.2%** | +0.6pp |
| `out-good-burn-10000-sleep-10000` | 10000 / 10000 | 73.2 / 73.2 / 73.2 (**73.2%**) | 73.2 / 73.3 / 73.2 (**73.2%**) | **0.0pp** |
| `out-bad-burn-10000-sleep-9500` | 10000 / 9500 | 63.1 / 63.1 / 63.3 (**63.2%**) | 60.5 / 60.4 / 60.5 (**60.5%**) | **−2.7pp** |
| `out-good-burn-10000-sleep-9500` | 10000 / 9500 | 63.1 / 63.2 / 63.1 (**63.1%**) | 63.5 / 63.5 / 63.5 (**63.5%**) | **+0.4pp** |
| `out-bad-burn-10000-sleep-9000` | 10000 / 9000 | 76.0 / 76.2 / 76.3 (**76.2%**) | 76.3 / 76.6 / 76.1 (**76.3%**) | **+0.1pp** |
| `out-bad-burn-9000-sleep-10000` | 9000 / 10000 | 74.5 / 74.2 / 74.5 (**74.4%**) | 73.2 / 73.2 / 73.2 (**73.2%**) | **−1.2pp** |
| `out-bad-burn-9500-sleep-10000` (run1/3) | 9500 / 10000 | 72.1 / 72.1 / 72.2 (**72.1%**) | 70.8 / 70.4 | **−1.5pp** |
| `out-bad-burn-9500-sleep-10000` (**run2**) | 9500 / 10000 | (同上 72.1%) | **67.8%** | **−4.3pp** |
| `out-bad-burn-1000-sleep-10000` (run1) | 1000 / 10000 | 98.7 / 98.7 / 98.7 (**98.7%**) | 94.8% | **−3.9pp** |
| `out-bad-burn-1000-sleep-10000` (run2/3) | 1000 / 10000 | (同上 98.7%) | **91.8% / 91.4%** | **−6.9 / −7.3pp** |

为了能快速理解差异，让 AI LLM 根据捕获到的记录，抓出各个记录的特性，实现出一个 HTML 交互界面来辅助理解，该源码在本仓库的 ：delayed-dequeue-phase-sim.html 。

在测试环境中，16 vCPU 对应的基础时间片为 2800us=700us*(1 + ilog2(8))（其中 8 是 `min(num_online_cpus(), 8)` ，因为复现环境的 CPU 为 16 ，所以选最小）；1 ms 闹钟 tick ，但 `NO_HRTICK` ；nanosleep 弹性延迟 slack ≈ 55 µs 。

## 复现场景流程讲解
> 以下数据来自 delayed-dequeue-phase-sim.html 的模拟得来，和实际复现相比有细微差别。

观察 delay_sleeper的 burn=1000 和 sleep=10000 的复现场景，先看 `delay_sleeper` 的工时存折：
![burn-1000-sleep-10000-0](images/burn-1000-sleep-10000-0.png)

可以发现，当 `delay_sleeper` 睡眠前检测到本次的运行超工时了，就会进行 delayed_sleep 。
先看相对起始的情景，此时 CPU2 的 `cfs_rq` 、`delay_sleeper` 和 `sync_wakeup_bench waker`（父进程）的运行状态：
> 由于该 HTML 界面是基于捕获的 trace 事件实现，且为了防止各变量的数值太大导致不方便理解，起始状态基于此时在系统中的相对状态。

![burn-1000-sleep-10000-1](images/burn-1000-sleep-10000-1.png)

在起始状态下，`sync_wakeup_bench waker` 正在运行，`delay_sleeper` 正在睡眠。而且注意它的 `vlag` ，这是它在睡眠前，调用 update_entity_lag() ，把剩余工时记录下来。

当 `delay_sleeper` 睡眠计时已到，由 CPU2 来唤醒但运行它，此时的状态为：
![burn-1000-sleep-10000-2](images/burn-1000-sleep-10000-2.png)

CPU2 调用 ttwu_do_activate() ，先给 `delay_sleeper` 更新 vruntime ，然后加入到就绪队列，见以下调用流程：
```
ttwu_do_activate()
  activate_task()
    enqueue_task()
      p->sched_class->enqueue_task() -> enqueue_task_fair()
        enqueue_entity()
```
见以下 enqueue_entity() ，仅列出相关的执行流程：
```c
static void
enqueue_entity(struct cfs_rq *cfs_rq, struct sched_entity *se, int flags)
{
	bool curr = cfs_rq->curr == se;

	/*
	 * If we're the current task, we must renormalise before calling
	 * update_curr().
	 */
	if (curr)
		place_entity(cfs_rq, se, flags);

	update_curr(cfs_rq);

	...
	if (!curr)
		place_entity(cfs_rq, se, flags);

	...
	if (!curr)
		__enqueue_entity(cfs_rq, se);
	se->on_rq = 1;

	...
}
```
1. 调用 update_curr() ，更新 `sync_wakeup_bench waker` 的 `vruntime` ，距上次 update_curr() ，现在已经跑了 124.4us 。随后调用 update_min_vruntime() ，由于此时 CPU2 仅有 `sync_wakeup_bench waker` ，所以 `cfs_rq->min_vruntime` 等于 `sync_wakeup_bench waker` 的 `vruntime` ，`cfs_rq->avg_vruntime` 等于 0 ，`cfs_rq->avg_load` 也等于 0 ，因为 CPU2 有且仅有一个任务，正在运行的任务已通过 __dequeue_entity() 从红黑树 tasks_timeline 移出。所以此时 CPU2 的平均虚拟运行时间 V = `cfs_rq->min_vruntime` 。
2. 调用 place_entity() ，给 `delay_sleeper` 更新 `vruntime` 和 `deadline` 。此更新操作根据此前保存的 `vlag` 作为**下一个** 的 `vlag'` ，根据公式：
	```
	vl_i = (W + w_i)*vl'_i / W` ，其中 vl'_i = vlag
	```
	计算出当前的 `vlag` 。此时 `W=1024`，因为目前就绪队列只有 `sync_wakeup_bench waker` ；`w_i=1024` ，这是 `delay_sleeper` 的权重；`vl'_i=2640us` ；根据公式得出：
	```
	vl_i = 2048 * 2640 / 1024 = 5280us
	```
	则 `delay_sleeper` 的 `vruntime` 等于：
	```
	V - vl_i= 124.4 - 5280 = -5155.6us
	```
	`deadline` 等于：
	```
	v_i + vslice = -5155.6 + 2800 = -2355.6us
	```
	> 注意，如果 `delay_sleeper` 的 `vlag` 为 0 ，则 `vruntime` 等于 `V` ，`deadline` 等于 `V + vslice` 。

3. 调用 __enqueue_entity() ，把 `delay_sleeper` 加入到 CPU2 的 CFS 红黑树，更新 `cfs_rq->avg_vruntime` 为：
	```
	key_i * w_i = (-5155.6-124.4) * 1024 = -5,406,720
	```
	更新 `cfs_rq->avg_load` 为 1024 。则此时的 CPU2 平均虚拟运行时间 V 为：
	```
	Σ(v_i-v0)*w_i/Σw_i + v0 = (-5,406,720 + 0) / 2048 + 124.4 = -2640 + 124.4 = -2515.6 µs
	``` 

> 关于在 place_entity() 的公式推演，以及为什么把 `vlag` 作为**下一个**的 `vlag'` 见该函数的注释。这里我也讲一下我自己的见解。
> 加入一个任务 i 到 CFS 就绪队列，则队列的平均虚拟运行时间 V 要加上新任务的 v_i 和 w_i ，更新为 V'，即 `V' = (Σw_j*v_j + w_i*v_i) / (W + w_i)` 。如果任务 i 的 v_i 比 V 很小（通常是进行了较长时间的睡眠），如果直接拿它的 v_i 更新，可能会瞬间拉低 V ，导致在队列中原本 `lag > 0` 的任务瞬间不合格（无工时可用），相当于给 CFS 就绪队列重新洗牌了。所以说任务 i 的 v_i 必须重新赋值，且范围在 (-slice * 2) <= V <= (slice * 2) 。
> 既然任务 i 的 v_i 不可信，那么有什么可信？又该如何更新 v_i ？一个任务从就绪队列移出时，调用 update_entity_lag() 记录 `vlag` 。而 vlag 为 `vl_i = V - v_i <=> v_i = V - vl_i` ，把 `V - vl_i` 代入公式，则：
> ```
> V' = (Σw_j*v_j + w_i*(V-vl_i)) / (W + w_i)
>    = (W*V + w_i*V - w_i*vl_i) / (W + w_i)  -->其中 W*V = Σw_j * Σw_j*v_j/Σw_j = Σw_j*v_j
>    = (V*(W + w_i) - w_i*l) / (W + w_i)
>    = V - w_i*vl_i / (W + w_i)
> ```
> 假设 `vl_i = 0` ，则 `V' = V` ；假设 `vl_i > 0` ，则 `V' < V` 。
> 如果 `vl_i = 0` ，那么任务 i 的 v_i 设为 V 。
> 如果 `vl_i > 0` ，结合代码上下文和情景可知，V 是调用 update_curr() 后更新的结果，且此时队列只有一个任务并且正在运行中（运行`sync_wakeup_bench waker`）。而 vl_i 是之前的，又或者是基于别的 CFS 队列算出的差值，那么 vl_i 也需推进 vl'_i ：
> ```
> vl'_i = V' - v_i
>       = V - w_i*vl_i / (W + w_i) - (V - vl_i)
>       = vl_i - w_i*vl_i / (W + w_i)
> ```
> 从中可发现，vl'_i 总是小于 vl_i 。结合 place_entity() 的注释理解，为了入队前后 lag 守恒，防止唤醒任务的正/负 lag 在并入加权平均时被稀释蒸发，vl_i 不能作为**现在**的 vl_i ，而是作为**以后**的 vl'_i ，使得计算出来的 vl_i 总是大于 vl'_i ：
> ```
> vl'_i = vl_i - w_i*vl_i / (W + w_i)
>       = ((W + w_i)*vl_i - w_i*vl_i) / (W + w_i)
> 
> (W + w_i)*vl'_i = (W + w_i)*vl_i - w_i*vl_i
>                 = W*vl_i
> 
> vl_i = (W + w_i)*vl'_i / W
> ```
> 这个可以理解为是“贷款”+“假设”，依赖于 `vl'_i = V - w_i*vl_i / (W + w_i) - (V - vl_i)` 的公式推演，预先在未来推演过去，就是先假设任务 i 已经通过 __enqueue_entity() 加入到就绪队列，把出队保存的 `se->vlag` 当作入队后的目标 vl'_i，反算出入队前要用来计算 `v_i = V - vl_i` 的膨胀值 vl_i 。
> 然后回到公式 `vl'_i = V' - v_i = V' - (V - vl_i)` ，其中 `v_i = (V - vl_i)` 算出任务 i 的 v_i 。

完成后回到 ttwu_do_activate() ，调用 wakeup_preempt() ，由于当前任务和 `delay_sleeper` 的 `sched_class` 都是 FAIR ，调用 `->wakeup_preempt()` ，对应 `check_preempt_wakeup_fair()` 。关键流程如下：
```c
static void check_preempt_wakeup_fair(struct rq *rq, struct task_struct *p, int wake_flags)
{
	struct sched_entity *se = &donor->se, *pse = &p->se;
	...
	/*
	 * If @p has become the most eligible task, force preemption.
	 */
	if (pick_eevdf(cfs_rq) == pse)
		goto preempt;

	return;

preempt:
	resched_curr_lazy(rq);
}
```
调用 pick_eevdf() 返回的就是 `delay_sleeper` ，原因是 `delay_sleeper` 的大正 `vlag` 把 V 拉低，使 `!entity_eligible(cfs_rq, curr)` ，所以只能选 `delay_sleeper` 。然后会把 `sync_wakeup_bench waker` 设置标签 `TIF_NEED_RESCHED_LAZY` 。

然后，因为是计时睡眠，所以 `sync_wakeup_bench waker` 是从用户层通过计时中断陷入内核层。从中断返回到用户层前，检测当前任务的标志位 `TIF_NEED_RESCHED_LAZY` ，其调用流程为：
```
irqentry_exit
  irqentry_exit_to_user_mode
    exit_to_user_mode_prepare
      exit_to_user_mode_loop
```
以下是 __exit_to_user_mode_loop() 的实现，仅列出涉及到的：
```c
__always_inline unsigned long exit_to_user_mode_loop(struct pt_regs *regs,
						     unsigned long ti_work)
{
	/*
	 * Before returning to user space ensure that all pending work
	 * items have been completed.
	 */
	while (ti_work & EXIT_TO_USER_MODE_WORK) {

		local_irq_enable_exit_to_user(ti_work);

		if (ti_work & (_TIF_NEED_RESCHED | _TIF_NEED_RESCHED_LAZY))
			schedule();

		...

		/*
		 * Disable interrupts and reevaluate the work flags as they
		 * might have changed while interrupts and preemption was
		 * enabled above.
		 */
		local_irq_disable_exit_to_user();

		...
	}

	/* Return the latest work state for arch_exit_to_user_mode() */
	return ti_work;
}
```

综上所述，这就是从唤醒到运行 `delay_sleeper` 的所有流程，后续就不详细说明。

`delay_sleeper` 运行 1ms 后，就进入睡眠，轮到 `sync_wakeup_bench waker` 运行：
![burn-1000-sleep-10000-3](images/burn-1000-sleep-10000-3.png)

这是 `delay_sleeper` 一个周期醒来后和睡眠后的 lag ：
![burn-1000-sleep-10000-4](images/burn-1000-sleep-10000-4.png)

接下来要加速了，这是 `delay_sleeper` 一个周期醒来后和睡眠后的 lag ，以及时间线：
![burn-1000-sleep-10000-5](images/burn-1000-sleep-10000-5.png)

继续加速，直到 `delay_sleeper` 因 `lag < 0` 陷入 `delayed_sleep` ：
![burn-1000-sleep-10000-6](images/burn-1000-sleep-10000-6.png)

所以说，`delay_sleeper` 的 `delayed_sleep` 是顺其自然的事，此时系统的状态如下：
![burn-1000-sleep-10000-7](images/burn-1000-sleep-10000-7.png)

此时 `sync_wakeup_bench` 子进程唤醒时是不会迁移到这里。

当时间来到 57ms 时，此时系统的状态如下：
![burn-1000-sleep-10000-8](images/burn-1000-sleep-10000-8.png)

`sync_wakeup_bench waker` 调用：
```
entity_tick()
  update_curr()
    update_deadline()
```
发现 deadline 期限已到，更新 deadline 并把它设为 `TIF_NEED_RESCHED_LAZY` 。从中断返回到用户层，执行 exit_to_user_mode_loop() 调用 schedule() 。由于 cfs 红黑树仅有一个任务，而且在 `delayed_sleep` ，所以继续 Pick 到当前任务，由于当前任务和前任务是一致的，在 pick_next_task_fair() 不会调用 set_next_entity() ，所以允许继续执行，并把 `TIF_NEED_RESCHED_LAZY` 清除。

时间来到 58ms 时，此时系统的状态如下：
![burn-1000-sleep-10000-9](images/burn-1000-sleep-10000-9.png)

`delay_sleeper` 的 `lag > 0`，可以从 CFS 红黑树移出，这是怎么移出的？同样在 `sync_wakeup_bench waker` 的 tick 中断中，调用 update_curr() ，它的 `vruntime` 更新为 49778.6us ，此时的队列平均虚拟运行时间 V 为：
```
Σv_i*w_i / Σw_i = (49011.6*1024 + 49778.6*1024) / (1024 + 1024)
		= 49395.1us
```
所以 `sync_wakeup_bench waker` 的 `lag < 0` ，即：
```
V - v_i = 49395.1 - 49778.6 = -383.5us
```
在 `update_curr()` 中：
```c
static void update_curr(struct cfs_rq *cfs_rq)
{
	struct sched_entity *curr = cfs_rq->curr;
	bool resched;

	...
	resched = update_deadline(cfs_rq, curr);
	...

	if (cfs_rq->nr_queued == 1)
		return;

	if (resched || did_preempt_short(cfs_rq, curr)) {
		resched_curr_lazy(rq);
		clear_buddies(cfs_rq, curr);
	}
}
```
由于此时它的 `deadline >= vruntime` ，所以 `resched == false` ，调用 did_preempt_short() ：
```c
static inline bool did_preempt_short(struct cfs_rq *cfs_rq, struct sched_entity *curr)
{
	if (!sched_feat(PREEMPT_SHORT))
		return false;

	if (curr->vlag == curr->deadline)
		return false;

	return !entity_eligible(cfs_rq, curr);
}
```
在本次复现中，内核的 `PREEMPT_SHORT` 是默认开启的。由于 `deadline` 在上一次 tick 中断更新，过后也没有陷入睡眠，所以第二个条件判断不成立。最后到 entity_eligible() ，根据以上的计算可知，它的 `lag < 0`，所以返回 `False` ，did_preempt_short() 返回 `True` 。给 `sync_wakeup_bench waker` 添加标签 `TIF_NEED_RESCHED_LAZY` 。从中断返回到用户层时，执行 exit_to_user_mode_loop() 调用 schedule() ，由于 cfs 红黑树仅有一个任务，而且在它 `lag > 0` ，所以调用 pick_eevdf() 能 pick 它，调用 dequeue_entities() ：
```c
static struct sched_entity *
pick_next_entity(struct rq *rq, struct cfs_rq *cfs_rq)
{
	struct sched_entity *se;

	...
	se = pick_eevdf(cfs_rq);
	if (se->sched_delayed) {
		dequeue_entities(rq, se, DEQUEUE_SLEEP | DEQUEUE_DELAYED);
		/*
		 * Must not reference @se again, see __block_task().
		 */
		return NULL;
	}
	return se;
}
```
在 dequeue_entity() ，检查到 `flags` 为包含 `DEQUEUE_DELAYED` ：
```c
static bool
dequeue_entity(struct cfs_rq *cfs_rq, struct sched_entity *se, int flags)
{
	...
	update_entity_lag(cfs_rq, se);
	...
	if (flags & DEQUEUE_DELAYED)
		finish_delayed_dequeue_entity(se);
	...
	return true;
}
```
去掉 `delayed_sleep` 标签，从红黑树移出，而且它的 `vlag` 重置为 0（因为开启 `DELAY_ZERO`）：
```c
static inline void finish_delayed_dequeue_entity(struct sched_entity *se)
{
	clear_delayed(se);
	if (sched_feat(DELAY_ZERO) && se->vlag > 0)
		se->vlag = 0;
}
```
此前已调用 update_entity_lag() ，更新 `vlag` ，并且大于 0 。但因开启 `DELAY_ZERO` ，仍把它设为 0 。

然后 pick_next_entity() 返回 NULL ，则跳转到标签 again 重新 Pick ：
```c
static struct task_struct *pick_task_fair(struct rq *rq)
{
	struct sched_entity *se;
	struct cfs_rq *cfs_rq;

again:
	cfs_rq = &rq->cfs;
	if (!cfs_rq->nr_queued)
		return NULL;

	do {
		/* Might not have done put_prev_entity() */
		if (cfs_rq->curr && cfs_rq->curr->on_rq)
			update_curr(cfs_rq);

		if (unlikely(check_cfs_rq_runtime(cfs_rq)))
			goto again;

		se = pick_next_entity(rq, cfs_rq);
		if (!se)
			goto again;
		cfs_rq = group_cfs_rq(se);
	} while (cfs_rq);

	return task_of(se);
}
```

所以现在 CPU2 仅有 `sync_wakeup_bench waker` ，此时 `V` 等于它的 `vruntime` 。

再然后，`delay_sleeper` 的睡眠计时已到，已把它加入就绪队列，但它还不能得到执行，因为 `sync_wakeup_bench waker` 有 `RUN_TO_PARITY` 保护：
![burn-1000-sleep-10000-10](images/burn-1000-sleep-10000-10.png)

`delay_sleeper` 加入到就绪队列后，调用 wakeup_preempt() ：
```
wakeup_preempt()
  donor->sched_class->wakeup_preempt()
  check_preempt_wakeup_fair()
    pick_eevdf()
```
```c
static struct sched_entity *pick_eevdf(struct cfs_rq *cfs_rq)
{
	...
	struct sched_entity *curr = cfs_rq->curr;

	if (curr && (!curr->on_rq || !entity_eligible(cfs_rq, curr)))
		curr = NULL;

	if (sched_feat(RUN_TO_PARITY) && curr && protect_slice(curr))
		return curr;

	...
}
```
结合当前复现场景，能否返回 curr ，即 `sync_wakeup_bench waker` 取决于 3 道门槛：
1. `entity_eligible(cfs_rq, curr)` 返回 `True` ，它仍有工时可使用；
2. 本次复现内核已开启 `RUN_TO_PARITY` ；
3. protect_slice() 返回 True 。

protect_slice() 的实现如下：
```c
static inline bool protect_slice(struct sched_entity *se)
{
	return se->vlag == se->deadline;
}
```

在 `delay_sleeper` 的睡眠计时已到之前，`sync_wakeup_bench` 子进程因读管道陷入睡眠，轮到 `sync_wakeup_bench waker` 执行时：
![burn-1000-sleep-10000-11](images/burn-1000-sleep-10000-11.png)

```c
static void
set_next_entity(struct cfs_rq *cfs_rq, struct sched_entity *se)
{
	...
	/* 'current' is not kept within the tree. */
	if (se->on_rq) {
		...

		set_protect_slice(se);
	}
	...
}
```
```c
/*
 * HACK, stash a copy of deadline at the point of pick in vlag,
 * which isn't used until dequeue.
 */
static inline void set_protect_slice(struct sched_entity *se)
{
	se->vlag = se->deadline;
}
```
所以回到 `delay_sleeper` 的睡眠计时已到那一刻，`sync_wakeup_bench waker` 仍继续执行，直到因为它的 `vruntime >= deadline` 更新 `deadline` 。使得在下次调用 pick_eevdf() 时，检测到 `se->vlag != se->deadline` ，才能 pick 并执行 `delay_sleeper` ：
![burn-1000-sleep-10000-12](images/burn-1000-sleep-10000-12.png)

接下来加快速度，跑 30 个周期看看：
![burn-1000-sleep-10000-13](images/burn-1000-sleep-10000-13.png)

由此可知，这个行为是有规律的。那粉色点（撞上 C (child) 领假余额）是什么意思？意思是 `sync_wakeup_bench` 子进程在 CPU2 运行时，`delay_sleeper` 的睡眠计时已到。因为子进程的 `vlag` 值很大（`slice * 2`），每次入队时全队平均虚拟运行时间 V 被大幅度拉低（`V' = V - 5600`）。
![burn-1000-sleep-10000-14](images/burn-1000-sleep-10000-14.png)

然后再到 `delay_sleeper` 入队，基于 V 更新它的 `vruntime` ：
![burn-1000-sleep-10000-15](images/burn-1000-sleep-10000-15.png)

当子进程从队列移出，V 再次重新，又大幅度拉高，使得 `delay_sleeper` 的 `vlag` 也大幅度变大：
![burn-1000-sleep-10000-16](images/burn-1000-sleep-10000-16.png)

为什么子进程每次入队时，CPU2 全队平均虚拟运行时间 V 被减去 5600us ？
我们先搞清楚 `sync_wakeup_bench` 子进程的定位，看子进程的代码可知，无论在 CPU3 还是在 CPU2 运行，运行时间相比 `delay_sleeper` 和 `sync_wakeup_bench waker` 都很短，仅有 10us 左右（复现环境的 CPU 频率为 4500MHz ）。
先设想一个起始场景，CPU3 正在运行一个 nice19 的忙循环任务。原本运行在 CPU2 的 child（子进程）通过 `migration/2` 迁入到 CPU3 的就绪队列，并且通过 move_queued_task() 调用 wakeup_preempt() 尝试抢占。此时假设 nice19 任务跑在 3300us 真实时间戳，全队 V 等于 nice19 任务的 `vruntime` ，即 `3300*1024/15 = 225280us` 。而且 child 的 `vlag = 0` ，所以它的 `vruntime` 等于 225280us 。当 __enqueue_entity() 完成后，全队 V 仍等于 225280us 。
nice19 的忙循环任务对应 bash 语句 `while :; do :; done` ，所以没有任何系统调用。假设它被 `RUN_TO_PARITY` 保护（`entity_eligible(cfs_rq, curr)` 返回 `True` 且 `vlag = deadline`），那么 nice19 任务的时间片用完后，在 tick 中断返回到用户层才会调度 child ；假设它没有被 `RUN_TO_PARITY` 保护，那么会在下一个 tick 中断返回到用户层时调度 child 。
这两个假设都让 child 获得较多的 `vlag` 余额（全队 V 比 child 的 `vruntime` 大），同时也是因为它运行时间短，在 CPU2 也是。在复现场景中，有规律且较为频繁的迁移和睡眠唤醒它，随着时间的推移，它的 `vlag` 会积累得越来越大，但会被限制到 `slice * 2` 。在离队时，调用 update_entity_lag() ，计算 `vlag` ：
```c
static void update_entity_lag(struct cfs_rq *cfs_rq, struct sched_entity *se)
{
	s64 vlag, limit;

	WARN_ON_ONCE(!se->on_rq);

	vlag = avg_vruntime(cfs_rq) - se->vruntime;
	limit = calc_delta_fair(max_t(u64, 2*se->slice, TICK_NSEC), se);

	se->vlag = clamp(vlag, -limit, limit);
}
```
在复现环境中，slice 为 2800us ，所以最大的 `vlag` 被限制为 5600 。
所以，现在假设 child 的 `vlag` 已经是 5600 ，在 CPU2 仅有且正在运行 `sync_wakeup_bench waker`（此时 V 等于 waker 的 `vruntime` ），唤醒 child 并入队，调用 place_entity() ，根据公式 `vl_i = (W + w_i)*vl'_i / W` ，其中 `vl'_i=5600` ，得出 `vl_i=11200` ，则 child 的 `vruntime` 为 `V - vl_i = V - 11200` 。则 V' 等于：
```
  (V*1024 + (V-11200)*1024) / 2048
= (1024V + 1024V-11468800) / 2048
= (2048V - 11468800) / 2048
= V - 5600
```
则意思是每当 child 入队，全队 V 立即减去 5600us 。
所以，也从中顺藤摸瓜，child 每次从 CPU2 唤醒、入队并立即被调度，是因为在 wakeup_preempt() -> check_preempt_wakeup_fair() -> pick_eevdf() ，检测到 `!entity_eligible(cfs_rq, curr)` 为 True ，因为 V 被大幅减少，比 `sync_wakeup_bench waker` 任务的 `vruntime` 小很多，则选择调度 child ，把 `sync_wakeup_bench waker` 设为 `TIF_NEED_RESCHED_LAZY` ，在从系统调用返回到用户层前调度它。

同样，迁回到 CPU3 ，情况也类似。CPU3 的 V 也会被大幅减少，导致 nice19 任务的 `vruntime` 大于 V ，把它设为 `TIF_NEED_RESCHED_LAZY`。在下次 tick 中断返回用户层前调度 child 。

好，以上就是一个复现场景的整体说明了，后续直接说明不同 `delay_sleeper` 的 `burn` 和 `sleeping` 的场景。
