/* SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
 *
 * Minimal process measurement wrapper for scripts/bench-filc.rb.
 * Spawns a child process, waits with wait4(), and writes a JSON line with
 * CLOCK_MONOTONIC wall seconds, user+sys CPU seconds, peak RSS (KiB), and
 * exit status to the specified metrics output file.
 *
 * Usage: measure_exec <metrics_json_path> -- <cmd> [args...]
 */
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#define _DARWIN_C_SOURCE 1

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double timespec_diff_sec(struct timespec a, struct timespec b) {
    return (double)(b.tv_sec - a.tv_sec) + (double)(b.tv_nsec - a.tv_nsec) * 1e-9;
}

static double timeval_sec(struct timeval tv) {
    return (double)tv.tv_sec + (double)tv.tv_usec * 1e-6;
}

int main(int argc, char **argv) {
    if (argc < 4 || strcmp(argv[2], "--") != 0) {
        fprintf(stderr, "usage: %s <metrics_json_path> -- <cmd> [args...]\n", argv[0]);
        return 2;
    }
    const char *metrics_path = argv[1];
    char **child_argv = &argv[3];

    struct timespec t0, t1;
    if (clock_gettime(CLOCK_MONOTONIC, &t0) != 0) {
        perror("clock_gettime");
        return 2;
    }

    pid_t pid = fork();
    if (pid < 0) {
        perror("fork");
        return 2;
    }
    if (pid == 0) {
        execvp(child_argv[0], child_argv);
        fprintf(stderr, "measure_exec: execvp(%s) failed: %s\n", child_argv[0], strerror(errno));
        _exit(127);
    }

    int status = 0;
    struct rusage ru;
    memset(&ru, 0, sizeof(ru));
    pid_t wp;
    do {
        wp = wait4(pid, &status, 0, &ru);
    } while (wp < 0 && errno == EINTR);
    if (wp < 0) {
        perror("wait4");
        return 2;
    }

    if (clock_gettime(CLOCK_MONOTONIC, &t1) != 0) {
        perror("clock_gettime");
        return 2;
    }

    double wall_s = timespec_diff_sec(t0, t1);
    double user_s = timeval_sec(ru.ru_utime);
    double sys_s = timeval_sec(ru.ru_stime);
    double cpu_s = user_s + sys_s;

    /* On Linux ru_maxrss is in KiB; on macOS ru_maxrss is in bytes. */
    long long rss_kib = (long long)ru.ru_maxrss;
#if defined(__APPLE__)
    rss_kib = (rss_kib + 1023) / 1024;
#endif

    int exit_code = -1;
    int term_signal = 0;
    if (WIFEXITED(status)) {
        exit_code = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        term_signal = WTERMSIG(status);
        exit_code = 128 + term_signal;
    }

    FILE *fp = fopen(metrics_path, "w");
    if (!fp) {
        perror("fopen metrics");
        return 2;
    }
    fprintf(fp,
            "{\"wall_s\":%.9f,\"user_s\":%.9f,\"sys_s\":%.9f,\"cpu_s\":%.9f,"
            "\"peak_rss_kib\":%lld,\"exit_code\":%d,\"signal\":%d}\n",
            wall_s, user_s, sys_s, cpu_s, rss_kib, exit_code, term_signal);
    if (fclose(fp) != 0) {
        perror("fclose metrics");
        return 2;
    }

    return exit_code;
}
