#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_ITERS 200000

struct shared {
	uint64_t lat[MAX_ITERS];
	uint64_t local;
	uint64_t remote;
	uint64_t target;
	uint64_t n;
	volatile uint64_t ready;
	volatile uint64_t done;
	int waker_cpu;
	int other_cpu;
};

static inline uint64_t now_ns(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

static int pin_cpu(int cpu)
{
	cpu_set_t set;
	CPU_ZERO(&set);
	CPU_SET(cpu, &set);
	return sched_setaffinity(0, sizeof(set), &set);
}

static int allow_two_cpus(int a, int b)
{
	cpu_set_t set;
	CPU_ZERO(&set);
	CPU_SET(a, &set);
	CPU_SET(b, &set);
	return sched_setaffinity(0, sizeof(set), &set);
}

static int cmp_u64(const void *a, const void *b)
{
	uint64_t x = *(const uint64_t *)a;
	uint64_t y = *(const uint64_t *)b;
	return (x > y) - (x < y);
}

static void child_loop(struct shared *sh, int p_data)
{
	uint64_t t0;
	int i;

	for (i = 0; i < (int)sh->target; i++) {
		/* Force the wakee to sleep on the other CPU, then widen the
		 * affinity so the parent's sync wakeup can pull it back. */
		do {
			if (pin_cpu(sh->other_cpu) < 0) {
				perror("child pin");
				_exit(2);
			}
			while (sched_getcpu() != sh->other_cpu)
				sched_yield();
			if (allow_two_cpus(sh->waker_cpu, sh->other_cpu) < 0) {
				perror("child widen");
				_exit(6);
			}
		} while (sched_getcpu() != sh->other_cpu);

		__sync_synchronize();
		sh->ready = (uint64_t)i + 1;

		if (read(p_data, &t0, sizeof(t0)) != (ssize_t)sizeof(t0))
			_exit(4);

		sh->lat[sh->n] = now_ns() - t0;
		if (sched_getcpu() == sh->waker_cpu)
			sh->local++;
		else
			sh->remote++;
		sh->n++;

		__sync_synchronize();
		sh->done = (uint64_t)i + 1;
	}
	_exit(0);
}

int main(int argc, char **argv)
{
	int waker_cpu = argc > 1 ? atoi(argv[1]) : 2;
	int other_cpu = argc > 2 ? atoi(argv[2]) : 3;
	int iters = argc > 3 ? atoi(argv[3]) : 20000;
	int p_data[2];
	struct shared *sh;
	pid_t pid;
	int i, status;
	uint64_t p50, p99, max;

	if (iters > MAX_ITERS)
		iters = MAX_ITERS;

	sh = mmap(NULL, sizeof(*sh), PROT_READ | PROT_WRITE,
		  MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (sh == MAP_FAILED) {
		perror("mmap");
		return 1;
	}
	memset(sh, 0, sizeof(*sh));
	sh->waker_cpu = waker_cpu;
	sh->other_cpu = other_cpu;
	sh->target = iters;

	if (pipe(p_data)) {
		perror("pipe");
		return 1;
	}

	pid = fork();
	if (pid < 0) {
		perror("fork");
		return 1;
	}
	if (pid == 0) {
		close(p_data[1]);
		child_loop(sh, p_data[0]);
	}

	close(p_data[0]);
	if (pin_cpu(waker_cpu) < 0) {
		perror("parent pin");
		return 1;
	}

	for (i = 0; i < iters; i++) {
		uint64_t t0;
		uint64_t spin;

		while (sh->ready < (uint64_t)i + 1)
			;

		/* Give the wakee time to actually block on the pipe. */
		spin = now_ns();
		while (now_ns() - spin < 20000ULL)
			;

		t0 = now_ns();
		if (write(p_data[1], &t0, sizeof(t0)) != (ssize_t)sizeof(t0))
			break;

		while (sh->done < (uint64_t)i + 1)
			;
	}

	waitpid(pid, &status, 0);
	if (sh->n == 0) {
		fprintf(stderr, "no samples\n");
		return 1;
	}

	qsort(sh->lat, sh->n, sizeof(sh->lat[0]), cmp_u64);
	p50 = sh->lat[sh->n * 50 / 100];
	p99 = sh->lat[sh->n * 99 / 100];
	max = sh->lat[sh->n - 1];

	printf("sync_wakeup waker_cpu=%d other_cpu=%d iters=%llu local=%llu remote=%llu local_pct=%.1f p50_us=%.1f p99_us=%.1f max_us=%.1f\n",
	       waker_cpu, other_cpu, (unsigned long long)sh->n,
	       (unsigned long long)sh->local, (unsigned long long)sh->remote,
	       sh->n ? 100.0 * (double)sh->local / (double)sh->n : 0.0,
	       (double)p50 / 1000.0, (double)p99 / 1000.0, (double)max / 1000.0);

	if (status != 0)
		fprintf(stderr, "child status=%d\n", status);
	return 0;
}
