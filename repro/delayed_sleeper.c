#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static inline unsigned long long now_ns(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (unsigned long long)ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

int main(int argc, char **argv)
{
	int cpu = argc > 1 ? atoi(argv[1]) : 0;
	int burn_us = argc > 2 ? atoi(argv[2]) : 10000;
	int sleep_us = argc > 3 ? atoi(argv[3]) : 1000;
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(cpu, &set);
	if (sched_setaffinity(0, sizeof(set), &set) < 0) {
		perror("sched_setaffinity");
		return 1;
	}

	fprintf(stderr, "delayed_sleeper: cpu=%d burn_us=%d sleep_us=%d\n",
		cpu, burn_us, sleep_us);

	for (;;) {
		unsigned long long start = now_ns();
		volatile unsigned long x = 0;

		while (now_ns() - start < (unsigned long long)burn_us * 1000ULL)
			x++;

		struct timespec ts = {
			.tv_sec = sleep_us / 1000000,
			.tv_nsec = (long)(sleep_us % 1000000) * 1000L,
		};
		nanosleep(&ts, NULL);
	}
	return 0;
}
