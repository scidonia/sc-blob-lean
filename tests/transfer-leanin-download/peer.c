/*
 * The scripted loopback peer for the LeanIn download contract.
 *
 * It binds only 127.0.0.1 on an ephemeral port and prints `PORT <n>` on startup. It serves
 * keep-alive HTTP/1.1 connections and reports structured events on standard output:
 *
 *   PORT <port>
 *   REQUEST <acceptId> <ordinal> <method> <path> <range>
 *   CLOSED <acceptId>
 *
 * `<range>` is `-` when the request carried no Range header, and otherwise the exact Range
 * header value. The peer answers each request head promptly on its own connection, and a
 * `QUIT` line on standard input ends the process after flushing its records.
 *
 * Modes (argv[1]):
 *   good8             object "abcdefgh"; HEAD 200 Content-Length 8 ETag "etag-b";
 *                     ranged GET 206 exact Content-Range and slice.
 *   good11            object "hello world"; HEAD 200 Content-Length 11 ETag "etag-a";
 *                     ranged GET 206 exact Content-Range and slice.
 *   head-no-length11  HEAD 200 with ETag and no Content-Length; GET answers 500.
 *   dl3-1             object "abcdefgh"; GET 200 Content-Length and slice, no Content-Range.
 *   dl3-2             range 0 correct 206; range 1 200 with body "efgh".
 *   dl3-3             range 0 correct 206; range 1 206 Content-Range bytes 0-3/8, body "efgh".
 *   dl3-4             range 0 correct 206; range 1 206 no Content-Range, body "efgh".
 *   dl3-5             range 0 correct 206; range 1 206 Content-Range bytes 4-7/8, CL 3, "efg".
 *   dl3-6             range 0 correct 206; range 1 206 chunked body "ef" (short).
 *   dl3-7             range 0 correct 206; range 1 206 chunked body "efghij" (long).
 *   dl4-conc          object "abcdefghijklmnop"; cap 2; gated bodies released by RELEASE.
 *   dl4-seq           object "abcdefgh"; cap 1; gated bodies released by RELEASE.
 *   dl5-head-404      HEAD 404 with Content-Length 0 and no body.
 *   dl5-head-gate     HEAD response head held until RELEASE <acceptId>, then 200 CL 8 ETag.
 *   dl5-gate          object "abcdefgh"; GET 206 head immediate, body held until RELEASE.
 *   dl7-short         GET 206 chunked Content-Range bytes 0-7/8 with 4-byte chunk "abcd";
 *                     body ends before the requested length.
 */

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define HEAD_CAP 65536u
#define MAX_CONNS 16

static const char object_hello[] = "hello world"; /* 11 bytes */
static const char object_abcdefgh[] = "abcdefgh";  /* 8 bytes */
static const char object_abcdefghijklmnop[] = "abcdefghijklmnop"; /* 16 bytes */

static const char *mode = "good11";

static int is_dl4_mode(void) {
  return strcmp(mode, "dl4-conc") == 0 || strcmp(mode, "dl4-seq") == 0;
}

static int dl4_cap(void) {
  return strcmp(mode, "dl4-conc") == 0 ? 2 : 1;
}

static int is_dl5_mode(void) {
  return strcmp(mode, "dl5-head-404") == 0 ||
         strcmp(mode, "dl5-head-gate") == 0 ||
         strcmp(mode, "dl5-gate") == 0;
}

static const char *dl4_object(int *total) {
  if (strcmp(mode, "dl4-conc") == 0) {
    *total = 16;
    return object_abcdefghijklmnop;
  }
  *total = 8;
  return object_abcdefgh;
}

static void emit(const char *format, ...) {
  va_list args;
  va_start(args, format);
  vfprintf(stdout, format, args);
  va_end(args);
  fflush(stdout);
}

static int send_all(int fd, const void *data, size_t length) {
  const unsigned char *cursor = (const unsigned char *)data;
  size_t sent = 0;
  while (sent < length) {
    ssize_t result = send(fd, cursor + sent, length - sent, MSG_NOSIGNAL);
    if (result < 0) {
      if (errno == EINTR) {
        continue;
      }
      return -1;
    }
    if (result == 0) {
      return -1;
    }
    sent += (size_t)result;
  }
  return 0;
}

typedef struct {
  int fd;
  int accept_id;
  int ordinal;
  unsigned char head[HEAD_CAP];
  size_t head_length;
  int gated;
  int dl5_gate;
  int pending_start;
  int pending_length;
  const char *pending_object;
} Conn;

static Conn conns[MAX_CONNS];
static int next_accept_id = 1;
static int dl4_open = 0;
static int dl4_max_open = 0;
static int dl4_requested = 0;
static int dl4_over = 0;

static void close_conn(int index, int report) {
  Conn *conn = &conns[index];
  if (conn->fd < 0) {
    return;
  }
  if (report) {
    emit("CLOSED %d\n", conn->accept_id);
  }
  if (is_dl4_mode()) {
    dl4_open--;
  }
  close(conn->fd);
  conn->fd = -1;
  conn->accept_id = 0;
  conn->ordinal = 0;
  conn->head_length = 0;
  conn->gated = 0;
  conn->dl5_gate = 0;
  conn->pending_start = 0;
  conn->pending_length = 0;
  conn->pending_object = NULL;
}

typedef struct {
  char method[16];
  char path[512];
  char range[256];
} Head;

static int starts_with_ci(const char *text, const char *prefix) {
  for (size_t i = 0; prefix[i] != '\0'; i++) {
    unsigned char c = (unsigned char)text[i];
    if (c == '\0') {
      return 0;
    }
    if (tolower(c) != tolower((unsigned char)prefix[i])) {
      return 0;
    }
  }
  return 1;
}

static int parse_range_value(const char *value, int *start, int *end) {
  if (!starts_with_ci(value, "bytes=")) {
    return 0;
  }
  const char *p = value + 6;
  char *tail = NULL;
  long first = strtol(p, &tail, 10);
  if (tail == p || *tail != '-') {
    return 0;
  }
  const char *q = tail + 1;
  char *tail2 = NULL;
  long last = strtol(q, &tail2, 10);
  if (tail2 == q) {
    return 0;
  }
  while (*tail2 == ' ' || *tail2 == '\t') {
    tail2++;
  }
  if (*tail2 != '\0') {
    return 0;
  }
  if (first < 0 || last < first) {
    return 0;
  }
  *start = (int)first;
  *end = (int)last;
  return 1;
}

/* Parse a complete request head. The buffer is NUL-terminated at head_end. */
static int parse_head(const unsigned char *head, size_t length, Head *out) {
  const char *text = (const char *)head;
  const char *sp = memchr(text, ' ', length);
  if (sp == NULL) {
    return -1;
  }
  size_t method_length = (size_t)(sp - text);
  if (method_length == 0 || method_length >= sizeof out->method) {
    return -1;
  }
  memcpy(out->method, text, method_length);
  out->method[method_length] = '\0';

  const char *target = sp + 1;
  const char *sp2 = memchr(target, ' ', length - (size_t)(target - text));
  if (sp2 == NULL) {
    return -1;
  }
  size_t path_length = (size_t)(sp2 - target);
  if (path_length == 0 || path_length >= sizeof out->path) {
    return -1;
  }
  memcpy(out->path, target, path_length);
  out->path[path_length] = '\0';
  out->range[0] = '\0';

  const char *cursor = NULL;
  for (size_t i = 0; i + 1 < length; i++) {
    if (head[i] == '\r' && head[i + 1] == '\n') {
      cursor = text + i + 2;
      break;
    }
  }
  while (cursor != NULL) {
    const char *line_end = strstr(cursor, "\r\n");
    if (line_end == NULL || line_end == cursor) {
      break;
    }
    if (starts_with_ci(cursor, "range:")) {
      const char *value = cursor + 6;
      while (value < line_end && (*value == ' ' || *value == '\t')) {
        value++;
      }
      size_t value_length = (size_t)(line_end - value);
      if (value_length >= sizeof out->range) {
        value_length = sizeof out->range - 1;
      }
      memcpy(out->range, value, value_length);
      out->range[value_length] = '\0';
      while (value_length > 0 &&
             (out->range[value_length - 1] == ' ' || out->range[value_length - 1] == '\t')) {
        out->range[--value_length] = '\0';
      }
    }
    cursor = line_end + 2;
  }
  return 0;
}

static int send_buffered(int fd, int code, const char *reason,
                         const char *content_range, const char *content_length,
                         const char *etag, const char *body, size_t body_length) {
  char head[1024];
  int used = snprintf(head, sizeof head, "HTTP/1.1 %d %s\r\n", code, reason);
  if (content_range != NULL) {
    used += snprintf(head + used, sizeof head - (size_t)used,
                     "Content-Range: %s\r\n", content_range);
  }
  if (content_length != NULL) {
    used += snprintf(head + used, sizeof head - (size_t)used,
                     "Content-Length: %s\r\n", content_length);
  }
  if (etag != NULL) {
    used += snprintf(head + used, sizeof head - (size_t)used, "ETag: %s\r\n", etag);
  }
  used += snprintf(head + used, sizeof head - (size_t)used,
                   "Content-Type: text/plain\r\nConnection: keep-alive\r\n\r\n");
  if (send_all(fd, head, (size_t)used) != 0) {
    return -1;
  }
  if (body != NULL && body_length > 0) {
    if (send_all(fd, body, body_length) != 0) {
      return -1;
    }
  }
  return 0;
}

static int send_chunked(int fd, int code, const char *reason,
                        const char *content_range, const char *chunk_data,
                        size_t chunk_length) {
  char head[1024];
  int used = snprintf(head, sizeof head, "HTTP/1.1 %d %s\r\n", code, reason);
  if (content_range != NULL) {
    used += snprintf(head + used, sizeof head - (size_t)used,
                     "Content-Range: %s\r\n", content_range);
  }
  used += snprintf(head + used, sizeof head - (size_t)used,
                   "Transfer-Encoding: chunked\r\nContent-Type: text/plain\r\n"
                   "Connection: keep-alive\r\n\r\n");
  if (send_all(fd, head, (size_t)used) != 0) {
    return -1;
  }
  char chunk_head[64];
  int chunk_head_length = snprintf(chunk_head, sizeof chunk_head, "%zx\r\n", chunk_length);
  if (send_all(fd, chunk_head, (size_t)chunk_head_length) != 0) {
    return -1;
  }
  if (chunk_length > 0 && send_all(fd, chunk_data, chunk_length) != 0) {
    return -1;
  }
  return send_all(fd, "\r\n0\r\n\r\n", 7);
}

static int send_range_good(int fd, const char *object, int total, int start, int end) {
  if (start < 0) {
    start = 0;
  }
  if (end >= total) {
    end = total - 1;
  }
  int length = (start <= end) ? end - start + 1 : 0;
  char content_range[64];
  char content_length[32];
  snprintf(content_range, sizeof content_range, "bytes %d-%d/%d", start, end, total);
  snprintf(content_length, sizeof content_length, "%d", length);
  return send_buffered(fd, 206, "Partial Content", content_range, content_length, NULL,
                       object + start, (size_t)length);
}

static int send_head_good(int fd, const char *content_length, const char *etag) {
  return send_buffered(fd, 200, "OK", NULL, content_length, etag, NULL, 0);
}

static int send_gated_head(int fd, int start, int end, int total) {
  int length = end - start + 1;
  char head[512];
  int used = snprintf(head, sizeof head,
                      "HTTP/1.1 206 Partial Content\r\n"
                      "Content-Range: bytes %d-%d/%d\r\n"
                      "Content-Length: %d\r\n"
                      "Content-Type: text/plain\r\n"
                      "Connection: keep-alive\r\n\r\n",
                      start, end, total, length);
  if (used < 0 || (size_t)used >= sizeof head) {
    return -1;
  }
  return send_all(fd, head, (size_t)used);
}

static int handle_dl4_request(int index, const Head *head) {
  Conn *conn = &conns[index];
  if (conn->gated) {
    emit("OVER %d request while body pending\n", conn->accept_id);
    dl4_over += 1;
    return -1;
  }
  if (strcmp(head->method, "HEAD") == 0) {
    int total = 0;
    dl4_object(&total);
    char content_length[32];
    snprintf(content_length, sizeof content_length, "%d", total);
    return send_buffered(conn->fd, 200, "OK", NULL, content_length, NULL, NULL, 0);
  }
  if (strcmp(head->method, "GET") != 0) {
    return send_buffered(conn->fd, 405, "Method Not Allowed", NULL, "0", NULL, NULL, 0);
  }
  int start = 0;
  int end = 0;
  if (!parse_range_value(head->range, &start, &end)) {
    return send_buffered(conn->fd, 400, "Bad Request", NULL, "0", NULL, NULL, 0);
  }
  int total = 0;
  const char *object = dl4_object(&total);
  if (start < 0) {
    start = 0;
  }
  if (end >= total) {
    end = total - 1;
  }
  if (end < start) {
    return send_buffered(conn->fd, 416, "Range Not Satisfiable", NULL, "0", NULL, NULL, 0);
  }
  int length = end - start + 1;
  if (send_gated_head(conn->fd, start, end, total) != 0) {
    return -1;
  }
  conn->gated = 1;
  conn->pending_start = start;
  conn->pending_length = length;
  conn->pending_object = object;
  return 0;
}

static void dl4_release(int accept_id) {
  for (int i = 0; i < MAX_CONNS; i++) {
    Conn *conn = &conns[i];
    if (conn->fd >= 0 && conn->accept_id == accept_id && conn->gated) {
      conn->gated = 0;
      if (send_all(conn->fd, conn->pending_object + conn->pending_start,
                   (size_t)conn->pending_length) != 0) {
        close_conn(i, 1);
      }
      return;
    }
  }
}

static void dl4_emit_census(void) {
  emit("CENSUS %d %d %d %d\n", dl4_open, dl4_max_open, dl4_requested, dl4_over);
}

static int handle_dl5_request(int index, const Head *head) {
  Conn *conn = &conns[index];
  if (strcmp(head->method, "HEAD") == 0) {
    if (strcmp(mode, "dl5-head-404") == 0) {
      return send_buffered(conn->fd, 404, "Not Found", NULL, "0", NULL, NULL, 0);
    }
    if (strcmp(mode, "dl5-head-gate") == 0) {
      conn->dl5_gate = 1;
      conn->gated = 0;
      return 0;
    }
    return send_head_good(conn->fd, "8", "\"etag-dl5\"");
  }
  if (strcmp(head->method, "GET") != 0) {
    return send_buffered(conn->fd, 405, "Method Not Allowed", NULL, "0", NULL, NULL, 0);
  }
  if (strcmp(mode, "dl5-gate") == 0) {
    int start = 0;
    int end = 0;
    if (!parse_range_value(head->range, &start, &end)) {
      return send_buffered(conn->fd, 400, "Bad Request", NULL, "0", NULL, NULL, 0);
    }
    int total = 8;
    if (start < 0) {
      start = 0;
    }
    if (end >= total) {
      end = total - 1;
    }
    if (end < start) {
      return send_buffered(conn->fd, 416, "Range Not Satisfiable", NULL, "0", NULL, NULL, 0);
    }
    int length = end - start + 1;
    if (send_gated_head(conn->fd, start, end, total) != 0) {
      return -1;
    }
    conn->gated = 1;
    conn->dl5_gate = 2;
    conn->pending_start = start;
    conn->pending_length = length;
    conn->pending_object = object_abcdefgh;
    return 0;
  }
  return send_buffered(conn->fd, 500, "Internal Server Error", NULL, "0", NULL, NULL, 0);
}

static void dl5_release(int accept_id) {
  for (int i = 0; i < MAX_CONNS; i++) {
    Conn *conn = &conns[i];
    if (conn->fd < 0 || conn->accept_id != accept_id) {
      continue;
    }
    if (conn->dl5_gate == 1) {
      conn->dl5_gate = 0;
      if (send_buffered(conn->fd, 200, "OK", NULL, "8", "\"etag-dl5\"", NULL, 0) != 0) {
        close_conn(i, 1);
      }
      return;
    }
    if (conn->dl5_gate == 2 && conn->gated) {
      conn->gated = 0;
      conn->dl5_gate = 0;
      if (send_all(conn->fd, conn->pending_object + conn->pending_start,
                   (size_t)conn->pending_length) != 0) {
        close_conn(i, 1);
      }
      return;
    }
    return;
  }
}

static int handle_request(int fd, const Head *head) {
  if (strcmp(head->method, "HEAD") == 0) {
    if (strcmp(mode, "head-no-length11") == 0) {
      return send_buffered(fd, 200, "OK", NULL, NULL, "\"etag-a\"", NULL, 0);
    }
    if (strcmp(mode, "good8") == 0) {
      return send_head_good(fd, "8", "\"etag-b\"");
    }
    if (strcmp(mode, "dl3-1") == 0 || strncmp(mode, "dl3-", 4) == 0) {
      return send_head_good(fd, "8", "\"etag-dl3\"");
    }
    return send_head_good(fd, "11", "\"etag-a\"");
  }
  if (strcmp(head->method, "GET") != 0) {
    return send_buffered(fd, 405, "Method Not Allowed", NULL, "0", NULL, NULL, 0);
  }

  if (strcmp(mode, "dl7-short") == 0) {
    return send_chunked(fd, 206, "Partial Content", "bytes 0-7/8", "abcd", 4);
  }

  int start = 0;
  int end = 0;
  int has_range = parse_range_value(head->range, &start, &end);

  if (strcmp(mode, "head-no-length11") == 0) {
    return send_buffered(fd, 500, "Internal Server Error", NULL, "0", NULL, NULL, 0);
  }
  if (strcmp(mode, "dl3-1") == 0) {
    int s = has_range ? start : 0;
    int e = has_range ? end : 7;
    int length = e - s + 1;
    char content_length[32];
    snprintf(content_length, sizeof content_length, "%d", length);
    return send_buffered(fd, 200, "OK", NULL, content_length, NULL,
                         object_abcdefgh + s, (size_t)length);
  }
  if (strncmp(mode, "dl3-", 4) == 0) {
    int s = has_range ? start : 0;
    int e = has_range ? end : 7;
    if (s != 4) {
      return send_range_good(fd, object_abcdefgh, 8, s, e);
    }
    if (strcmp(mode, "dl3-2") == 0) {
      return send_buffered(fd, 200, "OK", NULL, "4", NULL, object_abcdefgh + 4, 4);
    }
    if (strcmp(mode, "dl3-3") == 0) {
      return send_buffered(fd, 206, "Partial Content", "bytes 0-3/8", "4", NULL,
                           object_abcdefgh + 4, 4);
    }
    if (strcmp(mode, "dl3-4") == 0) {
      return send_buffered(fd, 206, "Partial Content", NULL, "4", NULL,
                           object_abcdefgh + 4, 4);
    }
    if (strcmp(mode, "dl3-5") == 0) {
      return send_buffered(fd, 206, "Partial Content", "bytes 4-7/8", "3", NULL,
                           object_abcdefgh + 4, 3);
    }
    if (strcmp(mode, "dl3-6") == 0) {
      return send_chunked(fd, 206, "Partial Content", "bytes 4-7/8", "ef", 2);
    }
    if (strcmp(mode, "dl3-7") == 0) {
      return send_chunked(fd, 206, "Partial Content", "bytes 4-7/8", "efghij", 6);
    }
    return send_range_good(fd, object_abcdefgh, 8, s, e);
  }

  if (strcmp(mode, "good8") == 0) {
    if (!has_range) {
      return send_buffered(fd, 200, "OK", NULL, "8", "\"etag-b\"",
                           object_abcdefgh, 8);
    }
    return send_range_good(fd, object_abcdefgh, 8, start, end);
  }

  /* good11: ranged GET serves the exact slice, an unranged GET serves the whole object. */
  if (!has_range) {
    return send_buffered(fd, 200, "OK", NULL, "11", "\"etag-a\"", object_hello, 11);
  }
  return send_range_good(fd, object_hello, 11, start, end);
}

static void handle_conn(int index) {
  Conn *conn = &conns[index];
  for (;;) {
    if (conn->head_length >= sizeof conn->head) {
      close_conn(index, 1);
      return;
    }
    ssize_t got = recv(conn->fd, conn->head + conn->head_length,
                       sizeof conn->head - conn->head_length, MSG_DONTWAIT);
    if (got < 0) {
      if (errno == EINTR) {
        continue;
      }
      if (errno == EAGAIN || errno == EWOULDBLOCK) {
        return;
      }
      close_conn(index, 1);
      return;
    }
    if (got == 0) {
      close_conn(index, 1);
      return;
    }
    conn->head_length += (size_t)got;
    size_t head_end = 0;
    int found = 0;
    for (size_t i = 3; i < conn->head_length; i++) {
      if (conn->head[i - 3] == '\r' && conn->head[i - 2] == '\n' &&
          conn->head[i - 1] == '\r' && conn->head[i] == '\n') {
        head_end = i + 1;
        found = 1;
        break;
      }
    }
    if (!found) {
      continue;
    }
    if (head_end >= sizeof conn->head) {
      close_conn(index, 1);
      return;
    }
    conn->head[head_end] = '\0';
    Head parsed;
    if (parse_head(conn->head, head_end, &parsed) != 0) {
      close_conn(index, 1);
      return;
    }
    conn->ordinal += 1;
    if (is_dl4_mode()) {
      dl4_requested += 1;
    }
    emit("REQUEST %d %d %s %s %s\n", conn->accept_id, conn->ordinal, parsed.method, parsed.path,
         parsed.range[0] != '\0' ? parsed.range : "-");
    size_t remainder = conn->head_length - head_end;
    if (remainder > 0) {
      memmove(conn->head, conn->head + head_end, remainder);
    }
    conn->head_length = remainder;
    if (is_dl4_mode()) {
      if (handle_dl4_request(index, &parsed) != 0) {
        close_conn(index, 1);
        return;
      }
    } else if (is_dl5_mode()) {
      if (handle_dl5_request(index, &parsed) != 0) {
        close_conn(index, 1);
        return;
      }
    } else if (handle_request(conn->fd, &parsed) != 0) {
      close_conn(index, 1);
      return;
    }
  }
}

int main(int argc, char **argv) {
  signal(SIGPIPE, SIG_IGN);
  if (argc >= 2) {
    mode = argv[1];
  }

  int listener = socket(AF_INET, SOCK_STREAM, 0);
  if (listener < 0) {
    perror("socket");
    return 1;
  }
  int reuse = 1;
  if (setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) != 0) {
    perror("setsockopt");
    close(listener);
    return 1;
  }
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) {
    perror("bind");
    close(listener);
    return 1;
  }
  if (listen(listener, 8) != 0) {
    perror("listen");
    close(listener);
    return 1;
  }
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("getsockname");
    close(listener);
    return 1;
  }
  emit("PORT %d\n", (int)ntohs(address.sin_port));

  for (int i = 0; i < MAX_CONNS; i++) {
    conns[i].fd = -1;
    conns[i].accept_id = 0;
    conns[i].ordinal = 0;
    conns[i].head_length = 0;
    conns[i].gated = 0;
    conns[i].dl5_gate = 0;
    conns[i].pending_start = 0;
    conns[i].pending_length = 0;
    conns[i].pending_object = NULL;
  }

  int stdin_open = 1;
  int quit = 0;
  char stdin_buffer[512];
  size_t stdin_length = 0;

  while (!quit) {
    struct pollfd fds[2 + MAX_CONNS];
    int map[2 + MAX_CONNS];
    nfds_t count = 0;

    fds[count].fd = listener;
    fds[count].events = POLLIN;
    fds[count].revents = 0;
    map[count] = -2;
    count++;

    if (stdin_open) {
      fds[count].fd = STDIN_FILENO;
      fds[count].events = POLLIN;
      fds[count].revents = 0;
      map[count] = -3;
      count++;
    }

    for (int i = 0; i < MAX_CONNS; i++) {
      if (conns[i].fd < 0) {
        continue;
      }
      fds[count].fd = conns[i].fd;
      fds[count].events = POLLIN;
      fds[count].revents = 0;
      map[count] = i;
      count++;
    }

    int ready = poll(fds, count, 1000);
    if (ready < 0) {
      if (errno == EINTR) {
        continue;
      }
      perror("poll");
      break;
    }

    for (nfds_t k = 0; k < count && !quit; k++) {
      short revents = fds[k].revents;
      if (revents == 0) {
        continue;
      }
      int target = map[k];
      if (target == -2) {
        if (revents & POLLIN) {
          struct sockaddr_in peer;
          socklen_t peer_length = sizeof peer;
          int fd = accept(listener, (struct sockaddr *)&peer, &peer_length);
          if (fd >= 0) {
            int slot = -1;
            for (int i = 0; i < MAX_CONNS; i++) {
              if (conns[i].fd < 0) {
                slot = i;
                break;
              }
            }
            if (is_dl4_mode()) {
              int accept_id = next_accept_id++;
              if (slot < 0 || dl4_open >= dl4_cap()) {
                emit("OVER %d connection cap exceeded\n", accept_id);
                dl4_over += 1;
                close(fd);
              } else {
                conns[slot].fd = fd;
                conns[slot].accept_id = accept_id;
                conns[slot].ordinal = 0;
                conns[slot].head_length = 0;
                conns[slot].gated = 0;
                conns[slot].dl5_gate = 0;
                conns[slot].pending_start = 0;
                conns[slot].pending_length = 0;
                conns[slot].pending_object = NULL;
                dl4_open += 1;
                if (dl4_open > dl4_max_open) {
                  dl4_max_open = dl4_open;
                }
              }
            } else if (slot < 0) {
              close(fd);
            } else {
              conns[slot].fd = fd;
              conns[slot].accept_id = next_accept_id++;
              conns[slot].ordinal = 0;
              conns[slot].head_length = 0;
              conns[slot].gated = 0;
              conns[slot].dl5_gate = 0;
            }
          }
        }
      } else if (target == -3) {
        if (revents & (POLLIN | POLLHUP | POLLERR)) {
          ssize_t got = read(STDIN_FILENO, stdin_buffer + stdin_length,
                             sizeof stdin_buffer - stdin_length);
          if (got < 0) {
            if (errno == EINTR) {
              continue;
            }
            if (errno != EAGAIN && errno != EWOULDBLOCK) {
              stdin_open = 0;
            }
          } else if (got == 0) {
            stdin_open = 0;
          } else {
            stdin_length += (size_t)got;
            size_t start = 0;
            for (size_t i = 0; i < stdin_length; i++) {
              if (stdin_buffer[i] != '\n') {
                continue;
              }
              size_t size = i - start;
              while (size > 0 && (stdin_buffer[start + size - 1] == '\r' ||
                                  stdin_buffer[start + size - 1] == ' ')) {
                size--;
              }
              if (size == 4 && memcmp(stdin_buffer + start, "QUIT", 4) == 0) {
                quit = 1;
              } else if (size == 6 && memcmp(stdin_buffer + start, "CENSUS", 6) == 0) {
                if (is_dl4_mode()) {
                  dl4_emit_census();
                }
              } else if (size > 8 &&
                         memcmp(stdin_buffer + start, "RELEASE ", 8) == 0) {
                if (is_dl4_mode()) {
                  int accept_id = 0;
                  for (size_t j = start + 8; j < start + size; j++) {
                    char c = stdin_buffer[j];
                    if (c < '0' || c > '9') {
                      break;
                    }
                    accept_id = accept_id * 10 + (c - '0');
                  }
                  if (accept_id > 0) {
                    dl4_release(accept_id);
                  }
                } else if (is_dl5_mode()) {
                  int accept_id = 0;
                  for (size_t j = start + 8; j < start + size; j++) {
                    char c = stdin_buffer[j];
                    if (c < '0' || c > '9') {
                      break;
                    }
                    accept_id = accept_id * 10 + (c - '0');
                  }
                  if (accept_id > 0) {
                    dl5_release(accept_id);
                  }
                }
              }
              start = i + 1;
            }
            if (start > 0) {
              memmove(stdin_buffer, stdin_buffer + start, stdin_length - start);
              stdin_length -= start;
            }
          }
        }
      } else if (target >= 0 && target < MAX_CONNS && conns[target].fd >= 0) {
        if (revents & (POLLERR | POLLNVAL)) {
          close_conn(target, 1);
          continue;
        }
        if (revents & (POLLIN | POLLHUP)) {
          handle_conn(target);
        }
      }
    }
  }

  for (int i = 0; i < MAX_CONNS; i++) {
    if (conns[i].fd >= 0) {
      close_conn(i, 0);
    }
  }
  close(listener);
  fflush(stdout);
  return 0;
}
