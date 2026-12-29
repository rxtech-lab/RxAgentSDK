#ifdef __linux__
#define _GNU_SOURCE
#include "CRxAgentProcess.h"
#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

// Linux 6.9 added pidfd group signaling. Build against older glibc headers too.
#ifndef PIDFD_SIGNAL_PROCESS_GROUP
#define PIDFD_SIGNAL_PROCESS_GROUP (1U << 2)
#endif

// Do not keep a copy of any job pipe or service socket alive. A descriptor
// between the two pidfds may have been opened concurrently by another thread.
static void close_interval(unsigned first, unsigned last, long maxfd) {
    if (first > last) return;
#ifdef SYS_close_range
    if (syscall(SYS_close_range, first, last, 0) == 0) return;
#endif
    for (unsigned fd = first; fd <= last && fd < maxfd; fd++) close(fd);
}

// The host can be multithreaded. After fork use only signal-safe operations
// and Linux system calls, then _exit without running host cleanup handlers.
static void watch_lifetime(int owner, int child, long maxfd) {
    unsigned lo = owner < child ? owner : child;
    unsigned hi = owner < child ? child : owner;
    if (lo > 0) close_interval(0, lo - 1, maxfd);
    close_interval(lo + 1, hi - 1, maxfd);
    close_interval(hi + 1, UINT_MAX, maxfd);

    struct pollfd fds[] = {{owner, POLLIN, 0}, {child, POLLIN, 0}};
    int count;
    do { count = poll(fds, 2, -1); } while (count < 0 && errno == EINTR);
    if (count > 0 && (fds[0].revents & POLLIN) && !fds[1].revents) {
        // Never signal a numeric PID after the original owner could have
        // reaped it. Older kernels can safely address only the leader.
        if (syscall(SYS_pidfd_send_signal, child, SIGKILL, NULL, PIDFD_SIGNAL_PROCESS_GROUP) < 0
            && errno == EINVAL) {
            syscall(SYS_pidfd_send_signal, child, SIGKILL, NULL, 0);
        }
    }
    _exit(0);
}

// Start before scheduling waitpid for the spawned session leader. A pidfd
// observes process death, unlike PR_SET_PDEATHSIG which would also kill a
// healthy job when the Swift worker thread that spawned it retires.
int rxagent_watch(pid_t child, pid_t *watcher) {
    *watcher = 0;
    if (child <= 1 || child == getpid()) return EINVAL;
    int owner_fd = syscall(SYS_pidfd_open, getpid(), 0);
    if (owner_fd < 0) return errno;
    int child_fd = syscall(SYS_pidfd_open, child, 0);
    int error = 0;
    if (child_fd < 0) {
        error = errno;
    } else {
        siginfo_t status = {0};
        // Only supervise our own live child in a dedicated session.
        if (waitid(P_PID, child, &status, WEXITED | WNOWAIT | WNOHANG) < 0) {
            error = errno;
        } else if (status.si_pid == 0) {
            if (getsid(child) != child) {
                error = EINVAL;
            } else {
                sigset_t blocked, previous;
                sigfillset(&blocked);
                error = pthread_sigmask(SIG_BLOCK, &blocked, &previous);
                if (!error) {
                    long maxfd = sysconf(_SC_OPEN_MAX);
                    pid_t pid = fork();
                    if (pid == 0) watch_lifetime(owner_fd, child_fd, maxfd);
                    if (pid < 0) error = errno;
                    else *watcher = pid;
                    pthread_sigmask(SIG_SETMASK, &previous, NULL);
                }
            }
        }
        close(child_fd);
    }
    close(owner_fd);
    return error;
}
#endif
