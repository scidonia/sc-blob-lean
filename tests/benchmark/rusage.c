/*
 * Child-process resource wrapper for the transfer benchmark.
 *
 * Runs one benchmark process, waits for it with wait4 so the child's user/system CPU time and
 * peak resident set size belong to that one mode and direction row, and merges those values into
 * the child's structured row. The child prints its row with the literal tokens
 * `@CPU_USER_MS@`, `@CPU_SYS_MS@`, and `@PEAK_RSS_KIB@`; this wrapper replaces each token with
 * its measured value after the child exits. The child's stderr is inherited unchanged, and the
 * child's exit status (or 128 + terminating signal) is returned.
 *
 * Usage: rusage <command> [args...]
 */

#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

/* Read all bytes from fd into a NUL-terminated malloc'd buffer. Returns NULL on failure. */
static char *read_all(int fd, size_t *out_length) {
  size_t capacity = 4096;
  size_t length = 0;
  char *buffer = malloc(capacity + 1);
  if (buffer == NULL)
    return NULL;
  for (;;) {
    if (length == capacity) {
      size_t next = capacity * 2;
      char *grown = realloc(buffer, next + 1);
      if (grown == NULL) {
        free(buffer);
        return NULL;
      }
      buffer = grown;
      capacity = next;
    }
    ssize_t got = read(fd, buffer + length, capacity - length);
    if (got < 0) {
      if (errno == EINTR)
        continue;
      free(buffer);
      return NULL;
    }
    if (got == 0)
      break;
    length += (size_t)got;
  }
  buffer[length] = '\0';
  *out_length = length;
  return buffer;
}

/* Write data to stdout, replacing every occurrence of the given tokens with their values. */
static int emit_row(const char *data, size_t length, char *const tokens[],
                    char *const values[], size_t token_count) {
  size_t position = 0;
  while (position < length) {
    size_t best_at = length;
    size_t best_token = 0;
    for (size_t token = 0; token < token_count; token++) {
      size_t token_length = strlen(tokens[token]);
      for (size_t at = position; at + token_length <= length; at++) {
        if (memcmp(data + at, tokens[token], token_length) == 0) {
          if (at < best_at) {
            best_at = at;
            best_token = token;
          }
          break;
        }
      }
    }
    if (best_at == length) {
      size_t remaining = length - position;
      if (remaining > 0 &&
          fwrite(data + position, 1, remaining, stdout) != remaining)
        return -1;
      return 0;
    }
    size_t plain = best_at - position;
    if (plain > 0 && fwrite(data + position, 1, plain, stdout) != plain)
      return -1;
    size_t value_length = strlen(values[best_token]);
    if (value_length > 0 &&
        fwrite(values[best_token], 1, value_length, stdout) != value_length)
      return -1;
    position = best_at + strlen(tokens[best_token]);
  }
  return 0;
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: %s <command> [args...]\n", argv[0]);
    return 2;
  }

  const char *tmpdir = getenv("TMPDIR");
  if (tmpdir == NULL || *tmpdir == '\0')
    tmpdir = "/tmp";
  size_t path_length =
      strlen(tmpdir) + strlen("/blob-benchmark-row.XXXXXX") + 1;
  char *path = malloc(path_length);
  if (path == NULL) {
    fprintf(stderr, "rusage: cannot allocate row path\n");
    return 1;
  }
  snprintf(path, path_length, "%s/blob-benchmark-row.XXXXXX", tmpdir);
  int fd = mkstemp(path);
  if (fd < 0) {
    fprintf(stderr, "rusage: cannot create temporary row file: %s\n",
            strerror(errno));
    free(path);
    return 1;
  }

  pid_t child = fork();
  if (child < 0) {
    fprintf(stderr, "rusage: fork failed: %s\n", strerror(errno));
    close(fd);
    unlink(path);
    free(path);
    return 1;
  }
  if (child == 0) {
    if (dup2(fd, STDOUT_FILENO) < 0) {
      fprintf(stderr, "rusage: cannot redirect child stdout: %s\n",
              strerror(errno));
      _exit(127);
    }
    close(fd);
    execvp(argv[1], &argv[1]);
    fprintf(stderr, "rusage: exec %s failed: %s\n", argv[1], strerror(errno));
    _exit(127);
  }
  close(fd);

  struct rusage usage;
  memset(&usage, 0, sizeof(usage));
  int status = 0;
  pid_t waited;
  do {
    waited = wait4(child, &status, 0, &usage);
  } while (waited < 0 && errno == EINTR);
  if (waited < 0) {
    fprintf(stderr, "rusage: wait4 failed: %s\n", strerror(errno));
    unlink(path);
    free(path);
    return 1;
  }

  int row_fd = open(path, O_RDONLY);
  size_t row_length = 0;
  char *row = NULL;
  if (row_fd >= 0) {
    row = read_all(row_fd, &row_length);
    close(row_fd);
  }
  unlink(path);
  free(path);

  int failed = 0;
  if (row == NULL) {
    fprintf(stderr, "rusage: cannot read child row output\n");
    failed = 1;
  } else if (row_length > 0) {
    char user_ms[64];
    char sys_ms[64];
    char rss_kib[64];
    double user = (double)usage.ru_utime.tv_sec * 1000.0 +
                  (double)usage.ru_utime.tv_usec / 1000.0;
    double sys = (double)usage.ru_stime.tv_sec * 1000.0 +
                 (double)usage.ru_stime.tv_usec / 1000.0;
    long rss = usage.ru_maxrss;
    if (rss < 0)
      rss = 0;
    snprintf(user_ms, sizeof(user_ms), "%.3f", user);
    snprintf(sys_ms, sizeof(sys_ms), "%.3f", sys);
    snprintf(rss_kib, sizeof(rss_kib), "%ld", rss);
    char *const tokens[3] = {"@CPU_USER_MS@", "@CPU_SYS_MS@",
                             "@PEAK_RSS_KIB@"};
    char *const values[3] = {user_ms, sys_ms, rss_kib};
    if (emit_row(row, row_length, tokens, values, 3) != 0) {
      fprintf(stderr, "rusage: cannot write benchmark row: %s\n",
              strerror(errno));
      failed = 1;
    }
  }
  free(row);
  if (failed)
    return 1;
  if (WIFEXITED(status))
    return WEXITSTATUS(status);
  if (WIFSIGNALED(status))
    return 128 + WTERMSIG(status);
  return 1;
}
