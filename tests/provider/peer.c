/*
 * The scripted loopback peer for the provider behavior checks.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, and serves one connection per
 * request. For a data request it captures the request-line method and target and the `Host`
 * field, increments its data-request count, and answers with those observed fields and the
 * count. `GET /__status` reports the count without incrementing it; `GET /__quit` ends the
 * peer. Headers other than `Host` are never stored or echoed, so no `Authorization`,
 * credential, or signature material is captured.
 *
 * It never resolves a name and never reaches a public network.
 */

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define HEAD_CAP 65536u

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

static int read_head(int fd, unsigned char *buffer, size_t capacity,
                     size_t *head_length) {
  size_t used = 0;
  while (used < capacity) {
    ssize_t received = recv(fd, buffer + used, capacity - used, 0);
    if (received <= 0)
      return -1;
    used += (size_t)received;
    for (size_t i = 3; i < used; i++) {
      if (buffer[i - 3] == '\r' && buffer[i - 2] == '\n' &&
          buffer[i - 1] == '\r' && buffer[i] == '\n') {
        *head_length = i + 1;
        return 0;
      }
    }
  }
  return -1;
}

/* Copy the method, target, and Host value out of one request head. Only those three fields are
 * retained; every other header line is discarded. */
static int request_fields(const unsigned char *head, size_t head_length,
                          char *method, size_t method_capacity,
                          char *target, size_t target_capacity,
                          char *host, size_t host_capacity) {
  char copy[HEAD_CAP + 1];
  if (head_length > HEAD_CAP)
    return -1;
  memcpy(copy, head, head_length);
  copy[head_length] = '\0';

  char *line_end = strstr(copy, "\r\n");
  if (line_end == NULL)
    return -1;
  *line_end = '\0';
  char *first_space = strchr(copy, ' ');
  if (first_space == NULL)
    return -1;
  *first_space = '\0';
  char *target_start = first_space + 1;
  char *second_space = strchr(target_start, ' ');
  if (second_space == NULL)
    return -1;
  *second_space = '\0';
  if (snprintf(method, method_capacity, "%s", copy) < 0 ||
      snprintf(target, target_capacity, "%s", target_start) < 0)
    return -1;

  host[0] = '\0';
  char *cursor = line_end + 2;
  while (cursor < copy + head_length) {
    char *next = strstr(cursor, "\r\n");
    if (next == NULL)
      break;
    size_t line_length = (size_t)(next - cursor);
    if (line_length == 0)
      break;
    *next = '\0';
    if (line_length > 5 && strncasecmp(cursor, "Host:", 5) == 0) {
      char *value = cursor + 5;
      while (*value == ' ' || *value == '\t')
        value++;
      if (snprintf(host, host_capacity, "%s", value) < 0)
        return -1;
      if (strlen(value) + 1 > host_capacity)
        return -1;
    }
    cursor = next + 2;
  }
  return host[0] == '\0' ? -1 : 0;
}

static int send_body(int fd, const char *body) {
  size_t length = strlen(body);
  char head[256];
  int written = snprintf(head, sizeof head,
                         "HTTP/1.1 200 OK\r\n"
                         "Content-Length: %zu\r\n"
                         "Connection: close\r\n"
                         "\r\n", length);
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)written) != 0)
    return -1;
  return send_all(fd, body, length);
}

int main(void) {
  signal(SIGPIPE, SIG_IGN);

  int listener = socket(AF_INET, SOCK_STREAM, 0);
  if (listener < 0) {
    perror("peer: socket");
    return 1;
  }
  int reuse = 1;
  if (setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) != 0) {
    perror("peer: setsockopt");
    return 1;
  }
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) {
    perror("peer: bind");
    return 1;
  }
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("peer: getsockname");
    return 1;
  }
  if (listen(listener, 4) != 0) {
    perror("peer: listen");
    return 1;
  }
  printf("PORT %u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);

  unsigned long count = 0;
  for (;;) {
    int client = accept(listener, NULL, NULL);
    if (client < 0) {
      if (errno == EINTR)
        continue;
      perror("peer: accept");
      return 1;
    }
    unsigned char buffer[HEAD_CAP];
    size_t head_length = 0;
    char method[32];
    char target[HEAD_CAP];
    char host[512];
    if (read_head(client, buffer, sizeof buffer, &head_length) != 0 ||
        request_fields(buffer, head_length, method, sizeof method,
                       target, sizeof target, host, sizeof host) != 0) {
      fprintf(stderr, "peer: malformed request\n");
      close(client);
      return 1;
    }
    if (strcmp(target, "/__quit") == 0) {
      int result = send_body(client, "BYE\n");
      close(client);
      if (result != 0)
        return 1;
      break;
    }
    if (strcmp(target, "/__status") == 0) {
      char body[64];
      if (snprintf(body, sizeof body, "COUNT %lu\n", count) < 0 ||
          send_body(client, body) != 0) {
        close(client);
        return 1;
      }
    } else {
      count++;
      char body[HEAD_CAP + 256];
      int written = snprintf(body, sizeof body,
                             "METHOD %s\nTARGET %s\nHOST %s\nCOUNT %lu\n",
                             method, target, host, count);
      if (written < 0 || (size_t)written >= sizeof body ||
          send_body(client, body) != 0) {
        close(client);
        return 1;
      }
    }
    close(client);
  }
  close(listener);
  return 0;
}
