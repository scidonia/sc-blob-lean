/*
 * The package-local scripted loopback peer for the bounded buffered-body cases.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, reads the request head, and serves
 * one response. It never reaches a name resolver or the public network.
 *
 * Modes:
 *   bounded        `200 OK` with `Content-Length: 5` and body `hello`, then exit; the typed
 *                  over-limit refusal case.
 *   early-release  `200 OK` with `Content-Length: 6` and the first five body octets `hello`, then
 *                  hold the connection while polling for the client's teardown. If no teardown
 *                  arrives before the bound, send the sixth octet `!` as the fallback that lets an
 *                  unbounded route finish. The second stdout line is
 *                  `closed-before-completion=true|false|peer-error`: only an observed EOF or reset
 *                  after all five octets were written reports `true`, while an unexpected poll or
 *                  socket error and an incomplete write report `peer-error`. The driver reads the
 *                  line after its buffered call returns.
 *
 * Usage: bounded-peer bounded|early-release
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
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define HEAD_CAP 65536u
#define EARLY_POLL_MS 2000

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

/* The result of watching for the client to release the carrier. */
enum teardown { TEARDOWN_CLOSED, TEARDOWN_TIMEOUT, TEARDOWN_PEER_ERROR };

/* Wait up to `timeout_ms` for the client to close or reset the connection. Data from the client is
 * not a teardown, so the wait continues under the same bound. An observed EOF or reset is
 * TEARDOWN_CLOSED only because the caller has already written all five body octets; an unexpected
 * poll or socket error is TEARDOWN_PEER_ERROR, never an affirmative teardown. */
static enum teardown wait_for_close(int fd, int timeout_ms) {
  long deadline = monotonic_ms() + timeout_ms;
  for (;;) {
    long remaining = deadline - monotonic_ms();
    if (remaining <= 0)
      return TEARDOWN_TIMEOUT;
    struct pollfd watched;
    watched.fd = fd;
    watched.events = POLLIN;
    watched.revents = 0;
    int ready = poll(&watched, 1, (int)remaining);
    if (ready < 0) {
      if (errno == EINTR)
        continue;
      return TEARDOWN_PEER_ERROR;
    }
    if (ready == 0)
      return TEARDOWN_TIMEOUT;
    unsigned char scratch[16];
    ssize_t received = recv(fd, scratch, sizeof scratch, 0);
    if (received == 0)
      return TEARDOWN_CLOSED;
    if (received < 0) {
      if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)
        continue;
      if (errno == ECONNRESET)
        return TEARDOWN_CLOSED;
      return TEARDOWN_PEER_ERROR;
    }
  }
}

/* Read up to and including the request head's terminating CRLFCRLF. */
static int read_head(int fd) {
  unsigned char buffer[HEAD_CAP];
  size_t used = 0;
  while (used < sizeof buffer) {
    ssize_t received = recv(fd, buffer + used, sizeof buffer - used, 0);
    if (received <= 0)
      return -1;
    used += (size_t)received;
    for (size_t i = 3; i < used; i++) {
      if (buffer[i - 3] == '\r' && buffer[i - 2] == '\n' &&
          buffer[i - 1] == '\r' && buffer[i] == '\n')
        return 0;
    }
  }
  return -1;
}

int main(int argc, char **argv) {
  if (argc != 2 ||
      (strcmp(argv[1], "bounded") != 0 && strcmp(argv[1], "early-release") != 0)) {
    fprintf(stderr, "usage: bounded-peer bounded|early-release\n");
    return 2;
  }
  int early_release = strcmp(argv[1], "early-release") == 0;
  signal(SIGPIPE, SIG_IGN);

  int listener = socket(AF_INET, SOCK_STREAM, 0);
  if (listener < 0) {
    perror("bounded-peer: socket");
    return 1;
  }
  int reuse = 1;
  if (setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) != 0) {
    perror("bounded-peer: setsockopt");
    return 1;
  }
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) {
    perror("bounded-peer: bind");
    return 1;
  }
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("bounded-peer: getsockname");
    return 1;
  }
  if (listen(listener, 1) != 0) {
    perror("bounded-peer: listen");
    return 1;
  }
  printf("PORT %u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);

  int client = accept(listener, NULL, NULL);
  if (client < 0) {
    perror("bounded-peer: accept");
    return 1;
  }
  close(listener);

  if (read_head(client) != 0) {
    fprintf(stderr, "bounded-peer: no complete request head\n");
    close(client);
    return 1;
  }
  if (!early_release) {
    static const char response[] = "HTTP/1.1 200 OK\r\n"
                                   "Content-Type: text/plain\r\n"
                                   "Content-Length: 5\r\n"
                                   "\r\n"
                                   "hello";
    int status = send_all(client, response, sizeof response - 1);
    close(client);
    return status == 0 ? 0 : 1;
  }

  static const char partial[] = "HTTP/1.1 200 OK\r\n"
                                "Content-Type: text/plain\r\n"
                                "Content-Length: 6\r\n"
                                "\r\n"
                                "hello";
  const char *teardown_report = "peer-error";
  if (send_all(client, partial, sizeof partial - 1) != 0) {
    /* An incomplete write is not an observed teardown. */
    teardown_report = "peer-error";
  } else {
    switch (wait_for_close(client, EARLY_POLL_MS)) {
    case TEARDOWN_CLOSED:
      teardown_report = "true";
      break;
    case TEARDOWN_TIMEOUT: {
      static const char completion = '!';
      if (send_all(client, &completion, 1) != 0) {
        teardown_report = "peer-error";
      } else {
        teardown_report = "false";
      }
      break;
    }
    case TEARDOWN_PEER_ERROR:
      teardown_report = "peer-error";
      break;
    }
  }
  printf("closed-before-completion=%s\n", teardown_report);
  fflush(stdout);
  shutdown(client, SHUT_WR);
  close(client);
  return 0;
}
