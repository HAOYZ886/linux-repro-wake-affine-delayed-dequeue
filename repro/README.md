# repro

> 这是**仪器**，不是答案。它只输出 `local%`（wakee 被唤醒后仍跑在 waker CPU 的比例）；
> 为什么 `DELAY_DEQUEUE` 会让 `local%` 掉，仍要你自己归因。

## 构建 / 投放

```bash
cd puzzles/003-wake-affine-delayed-dequeue/repro
./build-and-copy.sh
# 产物在 linux-lab/qemu-lab/share/003/；guest 里是 /mnt/host/003/
```

## 跑

```bash
cd /data/zyh/AI-Knowbase/linux-lab
LAB_KERNEL_DIR=$PWD/kernel/hist-003-bad  ./build.sh run --arch x86
# guest:
sh /mnt/host/003/guest.sh
```

非交互：

```bash
echo 'sh /mnt/host/003/guest.sh --poweroff' > linux-lab/qemu-lab/share/rc/autorun.sh
# 跑完删掉：rm -f linux-lab/qemu-lab/share/rc/autorun.sh
```

## 它做了什么

- waker 固定 CPU2，wakee 固定 CPU3；每次 wakee 先落回 CPU3、再阻塞，然后 waker
  `write()` 唤醒它，记录 wakee 唤醒后跑在哪个 CPU。
- CPU2 上跑一个 delayed sleeper（10ms burn / 10ms sleep），制造 `sched_delayed` 窗口。
- CPU3 放一个 nice 19 burner，避免 CPU3 idle 时 newidle balance 把 wakee 拉回 CPU3。
- 其它 CPU 压满，强制 root domain overutilized，让 `select_task_rq_fair()` 走
  `wake_affine()` 而不是 EAS。
- 每个 cell 跑 3 次 × 10000 iter；结果写到 `share/003/out/*.bench`。

## 预期

- no-sleeper 应接近 100% local。
- 坏树：`DELAY_DEQUEUE` on 的 local% 应低于 off。
- 好树：on/off 的 local% 应基本一致（差异消失）。
- 绝对数值会因 CPU 拓扑/负载漂移；看 on/off 的相对差，不要死抠绝对值。

## 排雷

- `taskset 0x...` 是 busybox 语法（HEX mask，必须带 `0x`）。
- `sched/features` 在 debugfs：`/sys/kernel/debug/sched/features`；写 `NO_DELAY_DEQUEUE` 关闭。
- 如果 no-sleeper 的 local% 不是接近 100%，先检查 CPU2 是否被别的任务占用，
  或 CPU3 是否 idle 导致 newidle 拉人；必要时调整 `start_load` 的负载。
- 不要把 `latency` 当主判据；本题看 `local%`。

## 仓库内的 trace 归档

- `repro/out/*/*-trace.zst` 为原始 ftrace 输出的 `zstd` 压缩包（原始未压缩共约 4.2 GB，压缩后约 168 MB）；如需直接阅读，可运行 `zstd -d <file>-trace.zst` 或 `zstdcat <file>-trace.zst | less`。
