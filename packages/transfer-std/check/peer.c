/*
 * The loopback peer for the blob-transfer-std package check.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, accepts one connection per
 * request (the Std adapter opens one connection per exchange), prints one `REQ` trace line per
 * request, and serves requests until killed. It never resolves a name or reaches the public
 * network.
 *
 * Modes:
 *   download <size>             HEAD reports <size> bytes; GET with Range answers 206 with that
 *                               slice of a deterministic byte pattern
 *   download-bad-status <size>  HEAD reports <size>; GET answers 200 with the whole body,
 *                               ignoring Range
 *   download-short <size>       HEAD reports <size>; GET answers 206 with one byte fewer than
 *                               the requested range
 *   download-cut <size>         HEAD reports <size>; GET sends the 206 head and at most one body
 *                               byte, then closes the connection
 *   head-error <size>           every HEAD answers 500 with an S3 <Error> document
 *   get-error <size>            HEAD succeeds; GET answers 500 with an S3 <Error> document
 *   put                         reads the declared body and answers 200 with a report of
 *                               method, target, declared length, payload hash header, and hex
 *                               body
 *   put-error                   reads the declared body and answers 500 with an S3 <Error>
 *                               document
 *   refuse-probe                waits briefly for any connection, prints `SEEN <0|1>`, exits
 *
 * Usage: peer <mode> [size]
 */

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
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

static const char error_document[] =
    "<Error><Code>InternalError</Code><Message>injected failure</Message></Error>";

static unsigned char pattern_byte(size_t index) {
  return (unsigned char)('a' + (index % 26));
}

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

/* Copy the first value of header `name` from the request head into `out`. */
static int header_value(const unsigned char *head, size_t head_length,
                        const char *name, char *out, size_t capacity) {
  size_t name_length = strlen(name);
  size_t pos = 0;
  int first = 1;
  while (pos < head_length) {
    size_t end = pos;
    while (end + 1 < head_length &&
           !(head[end] == '\r' && head[end + 1] == '\n'))
      end++;
    if (end + 1 >= head_length)
      break;
    size_t line_length = end - pos;
    if (!first) {
      if (line_length == 0)
        break;
      if (line_length > name_length &&
          strncasecmp((const char *)head + pos, name, name_length) == 0 &&
          ((const char *)head)[pos + name_length] == ':') {
        size_t start = pos + name_length + 1;
        while (start < end && (head[start] == ' ' || head[start] == '\t'))
          start++;
        size_t stop = end;
        while (stop > start && (head[stop - 1] == ' ' || head[stop - 1] == '\t'))
          stop--;
        size_t value_length = stop - start;
        if (value_length >= capacity)
          value_length = capacity - 1;
        memcpy(out, head + start, value_length);
        out[value_length] = '\0';
        return 1;
      }
    }
    first = 0;
    pos = end + 2;
  }
  return 0;
}

static int parse_long(const char *text, long *value) {
  errno = 0;
  char *stop = NULL;
  long parsed = strtol(text, &stop, 10);
  if (errno != 0 || stop == text || parsed < 0)
    return 0;
  *value = parsed;
  return 1;
}

static int parse_range(const char *text, size_t *start, size_t *stop) {
  if (strncasecmp(text, "bytes=", 6) != 0)
    return 0;
  const char *dash = strchr(text + 6, '-');
  if (dash == NULL || dash == text + 6 || dash[1] == '\0')
    return 0;
  char *end_first = NULL;
  char *end_last = NULL;
  unsigned long first = strtoul(text + 6, &end_first, 10);
  unsigned long last = strtoul(dash + 1, &end_last, 10);
  if (end_first != dash || end_last == dash + 1 || *end_last != '\0')
    return 0;
  if (last < first)
    return 0;
  *start = (size_t)first;
  *stop = (size_t)last;
  return 1;
}

static int send_response(int fd, const char *status, const char *content_type,
                         const void *body, size_t body_length) {
  char head[512];
  int written = snprintf(head, sizeof head,
                         "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\n\r\n",
                         status, content_type, body_length);
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)written) != 0)
    return -1;
  if (body_length > 0)
    return send_all(fd, body, body_length);
  return 0;
}

static int send_error(int fd) {
  return send_response(fd, "500 Internal Server Error", "application/xml",
                       error_document, sizeof error_document - 1);
}

static int send_error_head(int fd) {
  static const char head[] =
      "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n";
  return send_all(fd, head, sizeof head - 1);
}

static int send_pattern_range(int fd, size_t start, size_t length) {
  unsigned char buffer[4096];
  size_t sent = 0;
  while (sent < length) {
    size_t chunk = length - sent;
    if (chunk > sizeof buffer)
      chunk = sizeof buffer;
    for (size_t i = 0; i < chunk; i++)
      buffer[i] = pattern_byte(start + sent + i);
    if (send_all(fd, buffer, chunk) != 0)
      return -1;
    sent += chunk;
  }
  return 0;
}

static int send_head_response(int fd, size_t size) {
  char head[256];
  int written = snprintf(head, sizeof head,
                         "HTTP/1.1 200 OK\r\nContent-Length: %zu\r\n"
                         "ETag: \"std-etag\"\r\n\r\n",
                         size);
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  return send_all(fd, head, (size_t)written);
}

static int send_partial_head(int fd, size_t length, size_t start, size_t stop,
                             size_t total) {
  char head[512];
  int written = snprintf(head, sizeof head,
                         "HTTP/1.1 206 Partial Content\r\nContent-Length: %zu\r\n"
                         "Content-Range: bytes %zu-%zu/%zu\r\n\r\n",
                         length, start, stop, total);
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  return send_all(fd, head, (size_t)written);
}

static void put_hex(char *out, unsigned char value) {
  static const char digits[] = "0123456789abcdef";
  out[0] = digits[value >> 4];
  out[1] = digits[value & 0x0F];
}

/* Answer one download-side GET according to the mode. */
static int serve_get(int fd, const char *mode, size_t size,
                     const char *range_value) {
  if (strcmp(mode, "get-error") == 0)
    return send_error(fd);
  size_t start = 0;
  size_t stop = size == 0 ? 0 : size - 1;
  int has_range = range_value != NULL &&
                  parse_range(range_value, &start, &stop);
  if (size == 0) {
    start = 0;
    stop = 0;
  }
  size_t length = (size == 0 || stop < start) ? 0 : stop - start + 1;
  if (strcmp(mode, "download-bad-status") == 0) {
    char head[256];
    int written = snprintf(head, sizeof head,
                           "HTTP/1.1 200 OK\r\nContent-Length: %zu\r\n\r\n",
                           size);
    if (written < 0 || (size_t)written >= sizeof head)
      return -1;
    if (send_all(fd, head, (size_t)written) != 0)
      return -1;
    return send_pattern_range(fd, 0, size);
  }
  if (strcmp(mode, "download-short") == 0) {
    size_t actual = length == 0 ? 0 : length - 1;
    if (send_partial_head(fd, actual, start, stop, size) != 0)
      return -1;
    return send_pattern_range(fd, start, actual);
  }
  if (strcmp(mode, "download-cut") == 0) {
    if (send_partial_head(fd, length, start, stop, size) != 0)
      return -1;
    if (length > 1)
      return send_pattern_range(fd, start, 1);
    return 0;
  }
  /* download */
  if (!has_range)
    return send_response(fd, "200 OK", "application/octet-stream", NULL, 0);
  if (send_partial_head(fd, length, start, stop, size) != 0)
    return -1;
  return send_pattern_range(fd, start, length);
}

/* Read the request body from the bytes already received plus the socket. */
static unsigned char *read_body(int fd, long declared, const unsigned char *buffer,
                                size_t head_length, size_t have) {
  if (declared < 0 || (unsigned long)declared > (64UL * 1024UL * 1024UL)) {
    fprintf(stderr, "peer: unusable Content-Length\n");
    return NULL;
  }
  size_t total = (size_t)declared;
  unsigned char *body = malloc(total == 0 ? 1 : total);
  if (body == NULL)
    return NULL;
  size_t available = have > head_length ? have - head_length : 0;
  if (available > total)
    available = total;
  if (available > 0)
    memcpy(body, buffer + head_length, available);
  size_t received = available;
  while (received < total) {
    ssize_t got = recv(fd, body + received, total - received, 0);
    if (got <= 0) {
      fprintf(stderr, "peer: body ended before its declaration\n");
      free(body);
      return NULL;
    }
    received += (size_t)got;
  }
  return body;
}

static int serve_put(int fd, int fail, const unsigned char *buffer,
                     size_t head_length, size_t have, const char *method,
                     const char *target, const char *cli, const char *sha,
                     const char *capture_path) {
  long declared = -1;
  if (cli == NULL || !parse_long(cli, &declared)) {
    fprintf(stderr, "peer: put: no usable Content-Length\n");
    return -1;
  }
  unsigned char *body = read_body(fd, declared, buffer, head_length, have);
  if (body == NULL)
    return -1;
  size_t report_capacity = (size_t)declared * 2 + 512;
  char *report = malloc(report_capacity);
  if (report == NULL) {
    free(body);
    return -1;
  }
  int at = snprintf(report, report_capacity, "METHOD=%s TARGET=%s CL=%ld SHA=%s BODY=",
                    method, target, declared, sha == NULL ? "NONE" : sha);
  if (at < 0) {
    free(body);
    free(report);
    return -1;
  }
  for (long i = 0; i < declared; i++) {
    put_hex(report + at, body[i]);
    at += 2;
  }
  report[at] = '\0';
  free(body);
  if (capture_path != NULL) {
    FILE *capture = fopen(capture_path, "wb");
    if (capture != NULL) {
      fwrite(report, 1, (size_t)at, capture);
      fclose(capture);
    }
  }
  if (fail) {
    free(report);
    return send_error(fd);
  }
  int status = send_response(fd, "200 OK", "text/plain", report, (size_t)at);
  free(report);
  return status;
}

static int handle_request(int fd, const char *mode, size_t size,
                          unsigned char *buffer, size_t head_length,
                          size_t have, const char *capture_path) {
  char method[32] = "";
  char target[1024] = "";
  size_t pos = 0;
  while (pos < head_length && buffer[pos] != ' ' && pos + 1 < sizeof method) {
    method[pos] = (char)buffer[pos];
    pos++;
  }
  if (pos >= head_length || buffer[pos] != ' ')
    return -1;
  pos++;
  size_t target_pos = 0;
  while (pos < head_length && buffer[pos] != ' ' &&
         target_pos + 1 < sizeof target) {
    target[target_pos++] = (char)buffer[pos++];
  }

  char range_value[256] = "";
  char cl_value[64] = "";
  char sha_value[256] = "";
  int has_range = header_value(buffer, head_length, "Range", range_value,
                               sizeof range_value);
  int has_cl = header_value(buffer, head_length, "Content-Length", cl_value,
                            sizeof cl_value);
  int has_sha = header_value(buffer, head_length, "x-amz-content-sha256",
                             sha_value, sizeof sha_value);

  printf("REQ %s %s RANGE=%s CL=%s SHA=%s\n", method, target,
         has_range ? range_value : "NONE", has_cl ? cl_value : "NONE",
         has_sha ? sha_value : "NONE");
  fflush(stdout);

  if (strcmp(mode, "put") == 0 || strcmp(mode, "put-error") == 0) {
    if (strcmp(method, "PUT") != 0)
      return send_response(fd, "400 Bad Request", "text/plain", NULL, 0);
    return serve_put(fd, strcmp(mode, "put-error") == 0, buffer, head_length,
                     have, method, target, has_cl ? cl_value : NULL,
                     has_sha ? sha_value : NULL, capture_path);
  }
  if (strncmp(mode, "head-error", 10) == 0 && strcmp(method, "HEAD") == 0)
    return send_error_head(fd);
  if (strcmp(method, "HEAD") == 0)
    return send_head_response(fd, size);
  if (strcmp(method, "GET") == 0)
    return serve_get(fd, mode, size, has_range ? range_value : NULL);
  return send_response(fd, "405 Method Not Allowed", "text/plain", NULL, 0);
}

static int create_listener(void) {
  int listener = socket(AF_INET, SOCK_STREAM, 0);
  if (listener < 0) {
    perror("peer: socket");
    return -1;
  }
  int reuse = 1;
  if (setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) != 0) {
    perror("peer: setsockopt");
    close(listener);
    return -1;
  }
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) {
    perror("peer: bind");
    close(listener);
    return -1;
  }
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("peer: getsockname");
    close(listener);
    return -1;
  }
  if (listen(listener, 8) != 0) {
    perror("peer: listen");
    close(listener);
    return -1;
  }
  printf("PORT %u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);
  return listener;
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: peer <mode> [size]\n");
    return 2;
  }
  const char *mode = argv[1];
  int is_put = strcmp(mode, "put") == 0 || strcmp(mode, "put-error") == 0;
  const char *capture_path = NULL;
  size_t size = 0;
  if (is_put) {
    if (argc >= 3)
      capture_path = argv[2];
  } else if (argc >= 3) {
    size = (size_t)strtoull(argv[2], NULL, 10);
  }
  signal(SIGPIPE, SIG_IGN);

  int listener = create_listener();
  if (listener < 0)
    return 1;

  if (strcmp(mode, "refuse-probe") == 0) {
    struct pollfd probe;
    probe.fd = listener;
    probe.events = POLLIN;
    probe.revents = 0;
    int ready = poll(&probe, 1, 500);
    int seen = ready > 0 ? 1 : 0;
    if (seen) {
      int client = accept(listener, NULL, NULL);
      if (client >= 0)
        close(client);
    }
    printf("SEEN %d\n", seen);
    fflush(stdout);
    close(listener);
    return 0;
  }

  for (;;) {
    int client = accept(listener, NULL, NULL);
    if (client < 0) {
      if (errno == EINTR)
        continue;
      break;
    }
    unsigned char buffer[HEAD_CAP];
    size_t head_length = 0;
    size_t have = 0;
    if (read_head(client, buffer, sizeof buffer, &head_length, &have) == 0) {
      handle_request(client, mode, size, buffer, head_length, have, capture_path);
    }
    close(client);
  }
  close(listener);
  return 0;
}
