// guard <seconds> <MB> <command...>: runs the command in its own process group, and ends the whole group when it takes too long or too much
// memory (compressed memory included). Exit codes: the command's, 124 for the time, 125 for the memory.
#include <errno.h>
#include <libproc.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
static pid_t group;
static void stop(int number) { if (group) kill(-group, SIGKILL); _exit(128 + number); }
static unsigned long long used(void) {
    pid_t pids[512]; unsigned long long sum = 0;
    const int bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)group, pids, sizeof pids);
    for (int i = 0; i < bytes / (int)sizeof *pids; i++) { struct rusage_info_v4 r; if (pids[i] && !proc_pid_rusage(pids[i], RUSAGE_INFO_V4, (rusage_info_t *)&r)) sum += r.ri_phys_footprint; }
    return sum;
}
int main(int argc, char **argv) {
    if (argc < 4) return 2;
    const double seconds = atof(argv[1]); const unsigned long long most = strtoull(argv[2], 0, 10) << 20;
    if (!(group = fork())) { setpgid(0, 0); execvp(argv[3], argv + 3); perror(argv[3]); _exit(127); }
    setpgid(group, group); signal(SIGTERM, stop); signal(SIGINT, stop); signal(SIGHUP, stop);
    struct timespec t0, t; clock_gettime(CLOCK_MONOTONIC, &t0);
    for (;;) {
        int status; const pid_t done = waitpid(group, &status, WNOHANG);
        if (done == group) { kill(-group, SIGKILL); return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status); }
        clock_gettime(CLOCK_MONOTONIC, &t);
        const int late = (t.tv_sec - t0.tv_sec) + (t.tv_nsec - t0.tv_nsec) / 1e9 > seconds; const unsigned long long now = used();
        if (late || now > most) { kill(-group, SIGKILL); waitpid(group, &status, 0); fprintf(stderr, "[guard] ended: %s (%llu MB)\n", late ? "too slow" : "too much memory", now >> 20); return late ? 124 : 125; }
        usleep(20000);
    }
}
