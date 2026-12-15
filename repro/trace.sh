#!/bin/sh

TR=/sys/kernel/tracing
BASE=${BASE:-./}
BENCH=$BASE/sync_wakeup_bench
SLEEPER=$BASE/delayed_sleeper
OUT=$BASE/out
ITERS=${ITERS:-10000}

start_sleeper() {
	"$SLEEPER" 2 1000 1000 2>/dev/null &
	S=$!
	sleep 1
}
stop_sleeper() {
	kill "$S" 2>/dev/null || true
	sleep 1
}

run_bench() {
	tag=$1
	echo "===== $tag ====="
	echo 1 > $TR/tracing_on
	"$BENCH" 2 3 "$ITERS" 2>&1 | tee "$OUT/$tag.bench"
	echo 0 > $TR/tracing_on
	# 记录trace信息
	cat $TR/trace > "$OUT/$tag-trace"
	echo > $TR/trace
}

LOADPIDS=""
start_load() {
	for c in 0 1 4 5 6 7 8 9 10 11 12 13 14 15; do
		mask=$(printf '0x%x' $((1 << c)))
		for i in 1 2; do
			taskset "$mask" sh -c 'while :; do :; done' &
			LOADPIDS="$LOADPIDS $!"
		done
	done
	# Keep CPU3 non-idle so newidle balance doesn't pull the wakee back.
	nice -n 19 taskset 0x8 sh -c 'while :; do :; done' &
	LOADPIDS="$LOADPIDS $!"
	sleep 2
}
stop_load() {
	kill $LOADPIDS 2>/dev/null || true
	sleep 1
}

mkdir -p "$OUT"

mount -t debugfs none /sys/kernel/debug 2>/dev/null || true
echo "uname=$(uname -r)"
echo "features_before=$(cat /sys/kernel/debug/sched/features 2>/dev/null | tr ' ' '\n' | grep -i 'delay_dequeue')"

echo 16384 > $TR/buffer_size_kb
echo 0 > $TR/tracing_on && echo > $TR/trace
echo 4 > $TR/tracing_cpumask #仅追踪CPU2

echo 1 > $TR/events/sched/sched_switch/enable
echo 1 > $TR/events/sched/sched_wakeup/enable
echo 1 > $TR/events/sched/sched_waking/enable
echo 1 > $TR/events/sched/sched_migrate_task/enable
echo 1 > $TR/events/sched/sched_wake_idle_without_ipi/enable
echo 1 > $TR/events/ipi/enable

echo 'f:uc update_curr crq_nr_queued=cfs_rq->nr_queued curr_vruntime=cfs_rq->curr->vruntime curr_deadline=cfs_rq->curr->deadline crq_avg_vruntime=cfs_rq->avg_vruntime crq_avg_load=cfs_rq->avg_load crq_min_vruntime=cfs_rq->min_vruntime' > $TR/dynamic_events
echo 'f:uc_ret update_curr%return crq_nr_queued=cfs_rq->nr_queued curr_vruntime=cfs_rq->curr->vruntime curr_deadline=cfs_rq->curr->deadline crq_avg_vruntime=cfs_rq->avg_vruntime crq_avg_load=cfs_rq->avg_load crq_min_vruntime=cfs_rq->min_vruntime' >> $TR/dynamic_events

echo 'f:__ee __enqueue_entity se_vruntime=se->vruntime se_deadline=se->deadline crq_nr_queued=cfs_rq->nr_queued curr_vruntime=cfs_rq->curr->vruntime curr_deadline=cfs_rq->curr->deadline crq_avg_vruntime=cfs_rq->avg_vruntime crq_avg_load=cfs_rq->avg_load' >> $TR/dynamic_events
echo 'f:__ee_ret __enqueue_entity%return se_vruntime=se->vruntime se_deadline=se->deadline crq_nr_queued=cfs_rq->nr_queued curr_vruntime=cfs_rq->curr->vruntime curr_deadline=cfs_rq->curr->deadline crq_avg_vruntime=cfs_rq->avg_vruntime crq_avg_load=cfs_rq->avg_load' >> $TR/dynamic_events

echo 'f:__de __dequeue_entity se_vruntime=se->vruntime se_deadline=se->deadline crq_nr_queued=cfs_rq->nr_queued curr_vruntime=cfs_rq->curr->vruntime curr_deadline=cfs_rq->curr->deadline crq_avg_vruntime=cfs_rq->avg_vruntime crq_avg_load=cfs_rq->avg_load' >> $TR/dynamic_events
echo 'f:__de_ret __dequeue_entity%return se_vruntime=se->vruntime se_deadline=se->deadline crq_nr_queued=cfs_rq->nr_queued curr_vruntime=cfs_rq->curr->vruntime curr_deadline=cfs_rq->curr->deadline crq_avg_vruntime=cfs_rq->avg_vruntime crq_avg_load=cfs_rq->avg_load' >> $TR/dynamic_events

echo 'f:rde requeue_delayed_entity se_vruntime=se->vruntime se_deadline=se->deadline crq_nr_queued=se->cfs_rq->nr_queued curr_vruntime=se->cfs_rq->curr->vruntime curr_deadline=se->cfs_rq->curr->deadline crq_avg_vruntime=se->cfs_rq->avg_vruntime crq_avg_load=se->cfs_rq->avg_load crq_min_vruntime=se->cfs_rq->min_vruntime' >> $TR/dynamic_events
echo 'f:rde_ret requeue_delayed_entity%return se_vruntime=se->vruntime se_deadline=se->deadline crq_nr_queued=se->cfs_rq->nr_queued curr_vruntime=se->cfs_rq->curr->vruntime curr_deadline=se->cfs_rq->curr->deadline crq_avg_vruntime=se->cfs_rq->avg_vruntime crq_avg_load=se->cfs_rq->avg_load crq_min_vruntime=se->cfs_rq->min_vruntime' >> $TR/dynamic_events

echo 'f:pe place_entity se_vruntime=se->vruntime se_deadline=se->deadline crq_nr_queued=cfs_rq->nr_queued curr_vruntime=cfs_rq->curr->vruntime curr_deadline=cfs_rq->curr->deadline crq_avg_vruntime=cfs_rq->avg_vruntime crq_avg_load=cfs_rq->avg_load crq_min_vruntime=cfs_rq->min_vruntime' >> $TR/dynamic_events
echo 'f:pe_ret place_entity%return se_vruntime=se->vruntime se_deadline=se->deadline crq_nr_queued=cfs_rq->nr_queued curr_vruntime=cfs_rq->curr->vruntime curr_deadline=cfs_rq->curr->deadline crq_avg_vruntime=cfs_rq->avg_vruntime crq_avg_load=cfs_rq->avg_load crq_min_vruntime=cfs_rq->min_vruntime' >> $TR/dynamic_events

echo 'f:ee enqueue_task_fair p_comm=p->comm:string p_pid=p->pid' >> $TR/dynamic_events

echo 'f:de_ret dequeue_entities%return ret=$retval' >> $TR/dynamic_events

echo 1 > $TR/events/fprobes/uc/enable
echo 1 > $TR/events/fprobes/uc_ret/enable
echo 1 > $TR/events/fprobes/__ee/enable
echo 1 > $TR/events/fprobes/__ee_ret/enable
echo 1 > $TR/events/fprobes/__de/enable
echo 1 > $TR/events/fprobes/__de_ret/enable
echo 1 > $TR/events/fprobes/rde/enable
echo 1 > $TR/events/fprobes/rde_ret/enable
echo 1 > $TR/events/fprobes/pe/enable
echo 1 > $TR/events/fprobes/pe_ret/enable
echo 1 > $TR/events/fprobes/ee/enable
echo 1 > $TR/events/fprobes/de_ret/enable

# Force the root domain overutilized so select_task_rq_fair() takes
# wake_affine() instead of find_energy_efficient_cpu().
start_load

# 1) DELAY_DEQUEUE on, no sleeper: baseline
echo DELAY_DEQUEUE > /sys/kernel/debug/sched/features
sleep 1
echo "features_on=$(cat /sys/kernel/debug/sched/features | tr ' ' '\n' | grep -i 'delay_dequeue')"
run_bench on-nosleeper-1
run_bench on-nosleeper-2
run_bench on-nosleeper-3

# 2) DELAY_DEQUEUE on, sleeper on CPU2
start_sleeper
run_bench on-sleeper-1
run_bench on-sleeper-2
run_bench on-sleeper-3
stop_sleeper

# 3) DELAY_DEQUEUE off, sleeper on CPU2
echo NO_DELAY_DEQUEUE > /sys/kernel/debug/sched/features
sleep 1
echo "features_off=$(cat /sys/kernel/debug/sched/features | tr ' ' '\n' | grep -i 'delay_dequeue')"
start_sleeper
run_bench off-sleeper-1
run_bench off-sleeper-2
run_bench off-sleeper-3
stop_sleeper

stop_load
echo DELAY_DEQUEUE > /sys/kernel/debug/sched/features
sleep 1
echo "features_restored=$(cat /sys/kernel/debug/sched/features | tr ' ' '\n' | grep -i 'delay_dequeue')"
echo DONE

echo 0 > $TR/events/enable
echo > $TR/dynamic_events
echo > $TR/trace
