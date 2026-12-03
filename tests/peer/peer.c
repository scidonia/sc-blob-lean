/*
 * The shared scripted loopback peer for the B3 transport checks.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, serves exactly one connection, and
 * exits. It never reaches a name resolver or the public network.
 *
 * Modes:
 *   normal   `200 OK` with a fixed five-byte body and a Content-Type field
 *   chunked  chunked `200 OK` with one `hello` chunk and one `X-Trailer: yes` trailer
 *   put      read the request head and the body its Content-Length declares, then answer with
 *            `CL=<n> BODY=<lowercase hex>` so the check can assert the peer-observed declared
 *            length and payload together
 *   hold     send a `Content-Length: 5` head and the first body byte, then block until the client
 *            closes; a parked read after the first byte is the deadline and cancellation case
 *
 * Usage: peer normal|chunked|put|hold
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
#define BODY_CAP (1024u * 1024u)

static const unsigned char fixed_body[] = "hello";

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
                     size_t *head_length, size_t *have) {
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
        *have = used;
        return 0;
      }
    }
  }
  return -1;
}

/* The decimal Content-Length of a request head, or -1 when absent or malformed. */
static long declared_length(const unsigned char *head, size_t head_length) {
  char copy[HEAD_CAP + 1];
  if (head_length > HEAD_CAP)
    return -1;
  memcpy(copy, head, head_length);
  copy[head_length] = '\0';
  char *line = copy;
  while (line != NULL && *line != '\0') {
    char *end = strstr(line, "\r\n");
    if (end != NULL)
      *end = '\0';
    if (strncasecmp(line, "Content-Length:", 15) == 0) {
      char *value = line + 15;
      while (*value == ' ' || *value == '\t')
        value++;
      errno = 0;
      char *stop = NULL;
      long length = strtol(value, &stop, 10);
      if (errno == 0 && stop != value && length >= 0)
        return length;
      return -1;
    }
    line = end == NULL ? NULL : end + 2;
  }
  return -1;
}

static int send_response(int fd, const char *body, size_t body_length) {
  char head[256];
  int written = snprintf(head, sizeof head,
                         "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
                         "X-Mode: scripted\r\nContent-Length: %zu\r\n\r\n",
                         body_length);
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)written) != 0)
    return -1;
  return send_all(fd, body, body_length);
}

static int serve_normal(int fd) {
  return send_response(fd, (const char *)fixed_body, sizeof fixed_body - 1);
}

static int serve_chunked(int fd) {
  static const char response[] =
      "HTTP/1.1 200 OK\r\n"
      "Content-Type: text/plain\r\n"
      "Transfer-Encoding: chunked\r\n"
      "Trailer: X-Trailer\r\n"
      "\r\n"
      "5\r\nhello\r\n"
      "0\r\n"
      "X-Trailer: yes\r\n"
      "\r\n";
  return send_all(fd, response, sizeof response - 1);
}

static int serve_put(int fd, const unsigned char *buffer, size_t head_length,
                     size_t have) {
  long declared = declared_length(buffer, head_length);
  if (declared < 0 || (size_t)declared > BODY_CAP) {
    fprintf(stderr, "peer: put: no usable Content-Length\n");
    return -1;
  }
  static const char hex[] = "0123456789abcdef";
  unsigned char body[BODY_CAP];
  size_t received = 0;
  size_t available = have - head_length;
  if (available > (size_t)declared)
    available = (size_t)declared;
  memcpy(body, buffer + head_length, available);
  received = available;
  while (received < (size_t)declared) {
    ssize_t got = recv(fd, body + received, (size_t)declared - received, 0);
    if (got <= 0) {
      fprintf(stderr, "peer: put: body ended before its declaration\n");
      return -1;
    }
    received += (size_t)got;
  }
  char report[2 * BODY_CAP + 64];
  int at = snprintf(report, sizeof report, "CL=%zu BODY=", received);
  if (at < 0)
    return -1;
  for (size_t i = 0; i < received; i++) {
    report[at++] = hex[body[i] >> 4];
    report[at++] = hex[body[i] & 0x0F];
  }
  report[at] = '\0';
  return send_response(fd, report, (size_t)at);
}

static int serve_hold(int fd) {
  static const char head[] =
      "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nh";
  if (send_all(fd, head, sizeof head - 1) != 0)
    return -1;
  unsigned char scratch[1024];
  for (;;) {
    ssize_t got = recv(fd, scratch, sizeof scratch, 0);
    if (got == 0)
      return 0;
    if (got < 0) {
      if (errno == EINTR)
        continue;
      return 0;
    }
  }
}

int main(int argc, char **argv) {
  if (argc != 2) {
    fprintf(stderr, "usage: peer normal|chunked|put|hold\n");
    return 2;
  }
  const char *mode = argv[1];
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
  if (listen(listener, 1) != 0) {
    perror("peer: listen");
    return 1;
  }
  printf("PORT %u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);

  int client = accept(listener, NULL, NULL);
  if (client < 0) {
    perror("peer: accept");
    return 1;
  }
  close(listener);

  unsigned char buffer[HEAD_CAP];
  size_t head_length = 0;
  size_t have = 0;
  if (read_head(client, buffer, sizeof buffer, &head_length, &have) != 0) {
    fprintf(stderr, "peer: no complete request head\n");
    close(client);
    return 1;
  }

  int status = 0;
  if (strcmp(mode, "normal") == 0)
    status = serve_normal(client);
  else if (strcmp(mode, "chunked") == 0)
    status = serve_chunked(client);
  else if (strcmp(mode, "put") == 0)
    status = serve_put(client, buffer, head_length, have);
  else if (strcmp(mode, "hold") == 0)
    status = serve_hold(client);
  else {
    fprintf(stderr, "peer: unknown mode %s\n", mode);
    status = 2;
  }
  close(client);
  return status == 0 ? 0 : 1;
}
