// spawn-ladder.c — parent-side spawn cost vs parent RSS: fork+exec vs posix_spawn.
//
// Dev-only harness (never shipped, not wired into bench.sh). It answers ONE
// question: how much does spawning the statusline cost *the parent* (Claude
// Code), as a function of the parent's anonymous-memory size and the spawn
// mechanism? fork() must copy the parent's page tables (cost scales with RSS);
// posix_spawn (glibc: clone(CLONE_VM|CLONE_VFORK)) copies nothing.
//
// Methodology (the two pilot-run traps this harness avoids):
//   * Interleaved paired A/B: each iteration times one fork+exec AND one
//     posix_spawn back-to-back inside ONE parent lifetime. Sequential blocks
//     drifted ~70% on this host; pairing makes drift hit both arms equally.
//   * RSS-asserted ballast: every page is dirtied, VmRSS is verified after
//     growth and re-verified after each batch (a pilot's 2 GB ballast silently
//     collapsed to 125 MB and produced a garbage row). The ballast is also
//     madvise(MADV_NOHUGEPAGE)d: with THP=always the kernel would back it with
//     2 MB pages, shrinking fork's page-table copy ~512x — but the live Claude
//     Code heap runs with AnonHugePages = 0, so 4 KB pages are the honest model.
//
// Timing includes child exec+exit+reap (waitpid), identical in both arms, so
// the fork-vs-spawn DELTA isolates the mechanism; the absolute number is the
// per-call cost a parent pays per statusline refresh. fork's later COW
// refaults in the parent are NOT counted (conservative).
//
// Build:  gcc -O2 -o spawn-ladder spawn-ladder.c
// Run:    ./spawn-ladder                          # child = /usr/bin/true
//         ./spawn-ladder ~/.claude/claude-statusline   # child = the real binary
// Child stdin/stdout are wired to /dev/null in both arms.
#define _GNU_SOURCE
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;
static char *const *child_argv;
static int devnull_r, devnull_w;
static posix_spawn_file_actions_t fa;  // built once in main; reused every call

static long rss_kb(void) {
    FILE *f = fopen("/proc/self/status", "r");
    char l[256];
    long kb = -1;
    while (f && fgets(l, sizeof l, f))
        if (!strncmp(l, "VmRSS:", 6)) { sscanf(l + 6, "%ld", &kb); break; }
    if (f) fclose(f);
    return kb;
}

static double now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e6 + ts.tv_nsec / 1e3;
}

static int cmpd(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

static double t_fork(void) {
    double t0 = now_us();
    pid_t p = fork();
    if (p == 0) {
        dup2(devnull_r, 0);
        dup2(devnull_w, 1);
        execv(child_argv[0], child_argv);
        _exit(127);
    }
    waitpid(p, NULL, 0);
    return now_us() - t0;
}

static double t_spawn(void) {
    double t0 = now_us();
    pid_t p;
    int rc = posix_spawn(&p, child_argv[0], &fa, NULL, child_argv, environ);
    if (rc) { fprintf(stderr, "posix_spawn: %s\n", strerror(rc)); exit(1); }
    waitpid(p, NULL, 0);
    return now_us() - t0;
}

int main(int argc, char **argv) {
    static char *defv[] = {"/usr/bin/true", NULL};
    child_argv = argc > 1 ? &argv[1] : defv;
    devnull_r = open("/dev/null", O_RDONLY);
    devnull_w = open("/dev/null", O_WRONLY);
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, devnull_r, 0);
    posix_spawn_file_actions_adddup2(&fa, devnull_w, 1);

    const int iters = 150;
    const long sizes_mb[] = {50, 250, 500, 1000};
    const int nsizes = sizeof sizes_mb / sizeof *sizes_mb;
    char *ballast = NULL;

    printf("child=%s  iters=%d  (interleaved fork/posix_spawn pairs; 4K pages forced)\n",
           child_argv[0], iters);
    printf("%9s %9s | %22s | %22s\n", "ballastMB", "VmRSS_MB",
           "fork+exec us min/p50", "posix_spawn us min/p50");

    for (int s = 0; s < nsizes; s++) {
        size_t want = (size_t)sizes_mb[s] * 1024 * 1024;
        free(ballast);  // fresh block per rung: realloc would memcpy ~0.5 GB of throwaway fill
        ballast = malloc(want);
        if (!ballast) { fprintf(stderr, "alloc failed\n"); return 1; }
        madvise(ballast, want, MADV_NOHUGEPAGE);
        for (size_t i = 0; i < want; i += 4096) ballast[i] = (char)i;

        long rss0 = rss_kb();
        if (rss0 < sizes_mb[s] * 1024 * 9 / 10) {
            fprintf(stderr, "RSS assert FAILED after touch: %ld MB < %ld MB\n",
                    rss0 / 1024, sizes_mb[s]);
            return 1;
        }

        double *tf = malloc(iters * sizeof *tf), *tp = malloc(iters * sizeof *tp);
        t_fork(); t_spawn();  // warmup pair
        for (int i = 0; i < iters; i++) { tf[i] = t_fork(); tp[i] = t_spawn(); }

        long rss1 = rss_kb();
        if (rss1 < sizes_mb[s] * 1024 * 9 / 10) {
            fprintf(stderr, "RSS collapsed mid-batch: %ld MB\n", rss1 / 1024);
            return 1;
        }

        qsort(tf, iters, sizeof *tf, cmpd);
        qsort(tp, iters, sizeof *tp, cmpd);
        printf("%9ld %9ld | %10.0f / %-9.0f | %10.0f / %-9.0f\n",
               sizes_mb[s], rss1 / 1024,
               tf[0], tf[iters / 2], tp[0], tp[iters / 2]);
        free(tf); free(tp);
    }
    return 0;
}
