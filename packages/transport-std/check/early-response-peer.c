/*
 * The package-local scripted loopback peer for the early-response upload case.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, and reads the request head and the
 * first `<prefix>` octets of the request body. The prefix is confirmed with the `FIONREAD`
 * detector, peeked with `MSG_PEEK`, and required to be exactly the expected first body piece;
 * only then is it consumed. The same `FIONREAD` detector later reports the octets that arrived
 * beyond that prefix, so the positive-prefix and zero-remainder observations share one control.
 *
 * The peer then reads control lines from standard input, one command per line:
 *
 *   RESPOND   the check sends it only after the source's gated second pull is in flight. The peer
 *             answers one final `403 Forbidden` with body `denied`, then consumes nothing further
 *             from the request.
 *   SNAPSHOT  the check sends it only after the call returned and the released pull completed. The
 *             peer reports the queued octets beyond the consumed prefix and exits.
 *
 * It prints `early-response prefix=<n>` after verifying the prefix and
 * `early-response queued=<n>` after the snapshot. It never reaches a name resolver or the public
 * network.
 *
 * Usage: early-response:<prefix>
 */

#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define PREFIX_CAP 65536u
#define PREFIX_WAIT_MS 5000L
#define SNAPSHOT_SETTLE_MS 250L
#define CONTROL_CAP 64u

static int send_all(int fd, const void *data, size_t length) {
  const unsigned char *bytes = (const unsigned char *)data;
  while (length > 0) {
    ssize_t sent = send(fd, bytes, length, MSG_NOSIGNAL);
    if (sent < 0) {
      if (errno == EINTR)
        continue;
      return -1;
    }
    bytes += (size_t)sent;
    length -= (size_t)sent;
  }
  return 0;
}

static long monotonic_ms(void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (long)now.tv_sec * 1000L + now.tv_nsec / 1000000L;
}

static void sleep_ms(long milliseconds) {
  struct timespec pause = { milliseconds / 1000, (milliseconds % 1000) * 1000000L };
  while (nanosleep(&pause, &pause) != 0 && errno == EINTR) {
  }
}

/* The one queue detector: the octets currently sitting unread on `fd`, or -1 when the socket
 * refuses the query. The positive-prefix wait and the final zero-remainder snapshot both read
 * this number, so neither observation depends on a separate mechanism. */
static int pending_bytes(int fd) {
  int pending = -1;
  if (ioctl(fd, FIONREAD, &pending) != 0)
    return -1;
  return pending;
}

/* Wait until at least `at_least` octets are queued, or fail at the deadline. */
static int wait_for_pending(int fd, int at_least, long timeout_ms) {
  long deadline = monotonic_ms() + timeout_ms;
  for (;;) {
    int pending = pending_bytes(fd);
    if (pending < 0)
      return -1;
    if (pending >= at_least)
      return 0;
    if (monotonic_ms() >= deadline)
      return -1;
    struct pollfd entry;
    memset(&entry, 0, sizeof entry);
    entry.fd = fd;
    entry.events = POLLIN;
    int ready = poll(&entry, 1, 5);
    if (ready < 0 && errno != EINTR)
      return -1;
  }
}

/* Read the request head one octet at a time, so no body octet is consumed before the prefix
 * detector sees it. Return 0 once the terminating CRLFCRLF has been read. */
static int read_head(int fd) {
  static const unsigned char pattern[4] = { '\r', '\n', '\r', '\n' };
  size_t matched = 0;
  for (;;) {
    unsigned char byte;
    ssize_t received = recv(fd, &byte, 1, 0);
    if (received <= 0)
      return -1;
    if (byte == pattern[matched])
      matched++;
    else
      matched = byte == '\r' ? 1 : 0;
    if (matched == 4)
      return 0;
  }
}

/* Confirm that at least `prefix` octets are queued and that every one of them is `expected`,
 * peeked without consuming; then consume exactly the prefix. */
static int read_prefix(int fd, size_t prefix, unsigned char expected) {
  if (wait_for_pending(fd, (int)prefix, PREFIX_WAIT_MS) != 0)
    return -1;
  unsigned char *buffer = malloc(prefix);
  if (buffer == NULL)
    return -1;
  ssize_t peeked = recv(fd, buffer, prefix, MSG_PEEK);
  if (peeked != (ssize_t)prefix) {
    free(buffer);
    return -1;
  }
  for (size_t index = 0; index < prefix; index++) {
    if (buffer[index] != expected) {
      free(buffer);
      return -1;
    }
  }
  size_t consumed = 0;
  while (consumed < prefix) {
    ssize_t received = recv(fd, buffer + consumed, prefix - consumed, 0);
    if (received <= 0) {
      free(buffer);
      return -1;
    }
    consumed += (size_t)received;
  }
  free(buffer);
  return 0;
}

/* Read one control command from standard input, without stdio buffering. */
static int read_control(char *buffer, size_t capacity) {
  size_t used = 0;
  for (;;) {
    char byte;
    ssize_t received = read(STDIN_FILENO, &byte, 1);
    if (received <= 0)
      return -1;
    if (byte == '\n')
      break;
    if (used + 1 >= capacity)
      return -1;
    buffer[used++] = byte;
  }
  buffer[used] = '\0';
  return 0;
}

int main(int argc, char **argv) {
  if (argc != 2 || strncmp(argv[1], "early-response:", 15) != 0) {
    fprintf(stderr, "usage: early-response-peer early-response:<prefix>\n");
    return 2;
  }
  char *stop = NULL;
  errno = 0;
  unsigned long prefix = strtoul(argv[1] + 15, &stop, 10);
  if (errno != 0 || stop == argv[1] + 15 || *stop != '\0' ||
      prefix == 0 || prefix > PREFIX_CAP) {
    fprintf(stderr, "early-response-peer: bad prefix\n");
    return 2;
  }
  signal(SIGPIPE, SIG_IGN);

  int listener = socket(AF_INET, SOCK_STREAM, 0);
  if (listener < 0) {
    perror("early-response-peer: socket");
    return 1;
  }
  int reuse = 1;
  if (setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) != 0) {
    perror("early-response-peer: setsockopt");
    return 1;
  }
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) {
    perror("early-response-peer: bind");
    return 1;
  }
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("early-response-peer: getsockname");
    return 1;
  }
  if (listen(listener, 1) != 0) {
    perror("early-response-peer: listen");
    return 1;
  }
  printf("PORT %u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);

  int client = accept(listener, NULL, NULL);
  if (client < 0) {
    perror("early-response-peer: accept");
    return 1;
  }
  close(listener);

  if (read_head(client) != 0) {
    fprintf(stderr, "early-response-peer: no complete request head\n");
    close(client);
    return 1;
  }
  /* The first scripted piece is 4096 octets of `a`; an upload that begins with anything else did
   * not carry the boundary this peer scripts. */
  if (read_prefix(client, (size_t)prefix, 97) != 0) {
    fprintf(stderr, "early-response-peer: no positive first body piece of %lu octets\n", prefix);
    close(client);
    return 1;
  }
  printf("early-response prefix=%lu\n", prefix);
  fflush(stdout);

  char control[CONTROL_CAP];
  if (read_control(control, sizeof control) != 0 || strcmp(control, "RESPOND") != 0) {
    fprintf(stderr, "early-response-peer: expected RESPOND, got \"%s\"\n", control);
    close(client);
    return 1;
  }

  static const char response[] = "HTTP/1.1 403 Forbidden\r\n"
                                 "Content-Type: text/plain\r\n"
                                 "Content-Length: 6\r\n"
                                 "\r\n"
                                 "denied";
  if (send_all(client, response, sizeof response - 1) != 0) {
    close(client);
    return 1;
  }

  if (read_control(control, sizeof control) != 0 || strcmp(control, "SNAPSHOT") != 0) {
    fprintf(stderr, "early-response-peer: expected SNAPSHOT, got \"%s\"\n", control);
    close(client);
    return 1;
  }
  sleep_ms(SNAPSHOT_SETTLE_MS);
  int queued = pending_bytes(client);
  printf("early-response queued=%d\n", queued);
  fflush(stdout);
  close(client);
  return 0;
}
