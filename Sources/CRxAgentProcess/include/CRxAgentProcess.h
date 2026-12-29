#pragma once
#ifdef __linux__
#include <stddef.h>
#include <sys/types.h>

int rxagent_spawn(pid_t *pid, const char *path, char *const argv[], char *const envp[],
                  const char *cwd, int input, int output, int error);
int rxagent_write(int fd, const void *bytes, size_t count);
int rxagent_watch(pid_t child, pid_t *watcher);
#endif
