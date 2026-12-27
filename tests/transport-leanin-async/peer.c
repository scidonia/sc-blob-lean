/*
 * The scripted loopback peer for the async LeanIn transport contract.
 *
 * Binds only 127.0.0.1 on an ephemeral port and prints `PORT <n>` on startup. Serves
 * keep-alive HTTP/1.1 connections and reports structured events on standard output:
 *
 *   ACCEPT <acceptId>
 *   REQUEST <acceptId> <ordinal> <path>
 *   REST <acceptId> <ordinal> <method> <body>
 *   RELEASED <acceptId>
 *   CLOSED <acceptId>
 *
 * Routes:
 *   /fixed     200 with Content-Length 5 and body "hello"; keep-alive.
 *   /large     chunked 200 with a deterministic 65536-byte body in 64 chunks of 1024 bytes,
 *              byte i equal to (i mod 251); usable with a non-retaining stream under a small
 *              buffered body bound; keep-alive after a completed write, and a client teardown
 *              during the write closes only that connection so the peer keeps running.
 *   /streamed  chunked 200: chunk "hello", then waits for a `NEXT` line on standard input
 *              before sending chunk " world", trailer `X-Trailer: yes` and the terminal chunk;
 *              the connection stays open for keep-alive unless the client closes it.
 *   /abandon   chunked 200 with chunk "hello", then reports `CLOSED <acceptId>` when the client
 *              tears the connection down; the peer keeps running to serve a later accept.
 *   /hold-a    200 with Content-Length 6 and body "hold-a"; the response is withheld until a
 *              `RELEASE` line on standard input.
 *   /hold-b    200 with Content-Length 6 and body "hold-b"; the response is withheld until a
 *              `RELEASE` line on standard input.
 *   /rest      201 Created with Content-Type application/json, Content-Length 18 and body
 *              `{"id":1,"ok":true}`; reads the declared Content-Length request body (bounded by
 *              `HEAD_CAP`; a malformed or oversized body closes that connection), emits one
 *              `REST <acceptId> <ordinal> <method> <body>` row after the body is complete (the
 *              `REQUEST` row is still emitted at the head with the same accept id and ordinal),
 *              and keeps the connection alive.
 *
 * Control lines on standard input:
 *   NEXT       releases one pending `/streamed` exchange, in connection order.
 *   RELEASE    sends every currently withheld `/hold-a` or `/hold-b` response; a RELEASE with
 *              nothing withheld is a no-op and does not credit a later hold.
 *
 * Synchronisation is purely event-driven through poll(2) over the listening socket, the active
 * connections, and standard input; no sleep or elapsed-time assumption steers a response.
 */

#include <arpa/inet.h>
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

#define LARGE_CHUNK_SIZE 1024u
#define LARGE_CHUNK_COUNT 64u
#define LARGE_BODY_CAP (LARGE_CHUNK_COUNT * (8u + LARGE_CHUNK_SIZE + 2u) + 8u)

static const char streamed_head[] =
    "HTTP/1.1 200 OK\r\n"
    "Content-Type: text/plain\r\n"
    "Transfer-Encoding: chunked\r\n"
    "Trailer: X-Trailer\r\n"
    "Connection: keep-alive\r\n"
    "\r\n";

static const char streamed_first_chunk[] = "5\r\nhello\r\n";
static const char streamed_second_chunk[] = "6\r\n world\r\n";
static const char streamed_trailer[] = "0\r\nX-Trailer: yes\r\n\r\n";

static const char fixed_response[] =
    "HTTP/1.1 200 OK\r\n"
    "Content-Length: 5\r\n"
    "Content-Type: text/plain\r\n"
    "Connection: keep-alive\r\n"
    "\r\n"
    "hello";

static const char not_found_response[] =
    "HTTP/1.1 404 Not Found\r\n"
    "Content-Length: 0\r\n"
    "Connection: keep-alive\r\n"
    "\r\n";

static const char large_head[] =
    "HTTP/1.1 200 OK\r\n"
    "Content-Type: application/octet-stream\r\n"
    "Transfer-Encoding: chunked\r\n"
    "Connection: keep-alive\r\n"
    "\r\n";

static const char hold_a_response[] =
    "HTTP/1.1 200 OK\r\n"
    "Content-Length: 6\r\n"
    "Content-Type: text/plain\r\n"
    "Connection: keep-alive\r\n"
    "\r\n"
    "hold-a";

static const char hold_b_response[] =
    "HTTP/1.1 200 OK\r\n"
    "Content-Length: 6\r\n"
    "Content-Type: text/plain\r\n"
    "Connection: keep-alive\r\n"
    "\r\n"
    "hold-b";

static const char rest_response[] =
    "HTTP/1.1 201 Created\r\n"
    "Content-Type: application/json\r\n"
    "Content-Length: 18\r\n"
    "Connection: keep-alive\r\n"
    "\r\n"
    "{\"id\":1,\"ok\":true}";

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


typedef enum {
  CONN_READING_HEAD,
  CONN_REST_BODY,
  CONN_STREAMED_GATED,
  CONN_ABANDONED,
  CONN_HELD,
  CONN_LARGE_WRITING
} ConnState;

typedef struct {
  int fd;
  int accept_id;
  int ordinal;
  ConnState state;
  int hold_route;
  unsigned char head[HEAD_CAP];
  size_t head_length;
  char rest_method[32];
  size_t rest_expected;
  unsigned char large_out[LARGE_BODY_CAP];
  size_t large_len;
  size_t large_off;
} Conn;

static Conn conns[MAX_CONNS];
static int next_accept_id = 1;
static int next_credit = 0;

static void close_conn(int index, int report) {
  Conn *conn = &conns[index];
  if (conn->fd < 0) {
    return;
  }
  if (report) {
    emit("CLOSED %d\n", conn->accept_id);
  }
  close(conn->fd);
  conn->fd = -1;
  conn->state = CONN_READING_HEAD;
  conn->accept_id = 0;
  conn->ordinal = 0;
  conn->hold_route = 0;
  conn->head_length = 0;
  conn->rest_method[0] = '\0';
  conn->rest_expected = 0;
  conn->large_len = 0;
  conn->large_off = 0;
}

/* Extract the request method token from a complete head. */
static int request_method(const Conn *conn, char *method, size_t capacity) {
  size_t i = 0;
  const unsigned char *head = conn->head;
  size_t length = conn->head_length;
  while (i < length && head[i] != ' ' && head[i] != '\r' && head[i] != '\n') {
    i++;
  }
  if (i == 0 || i >= length || head[i] != ' ' || i + 1 > capacity) {
    return -1;
  }
  memcpy(method, head, i);
  method[i] = '\0';
  return 0;
}

static int ascii_case_insensitive_equal(const char *left, size_t left_length,
                                        const char *right) {
  size_t right_length = strlen(right);
  if (left_length != right_length) {
    return 0;
  }
  for (size_t i = 0; i < left_length; i++) {
    char a = left[i];
    char b = right[i];
    if (a >= 'A' && a <= 'Z') {
      a = (char)(a - 'A' + 'a');
    }
    if (b >= 'A' && b <= 'Z') {
      b = (char)(b - 'A' + 'a');
    }
    if (a != b) {
      return 0;
    }
  }
  return 1;
}

/* Parse a declared Content-Length from the /rest request head. A missing header declares an
 * empty body; a duplicate, non-numeric, or over-cap count is malformed. */
static int parse_rest_content_length(const Conn *conn, size_t head_end, size_t *declared) {
  const char *head = (const char *)conn->head;
  size_t cursor = 0;
  while (cursor < head_end && head[cursor] != '\n') {
    cursor++;
  }
  if (cursor >= head_end) {
    return -1;
  }
  cursor++;
  int found = 0;
  size_t value = 0;
  while (cursor < head_end) {
    size_t line_start = cursor;
    while (cursor < head_end && head[cursor] != '\n') {
      cursor++;
    }
    if (cursor >= head_end) {
      return -1;
    }
    size_t line_end = cursor;
    cursor++;
    if (line_end > line_start && head[line_end - 1] == '\r') {
      line_end--;
    }
    if (line_end == line_start) {
      break;
    }
    const char *line = head + line_start;
    size_t line_length = line_end - line_start;
    size_t colon = 0;
    while (colon < line_length && line[colon] != ':') {
      colon++;
    }
    if (colon == line_length) {
      continue;
    }
    size_t name_end = colon;
    while (name_end > 0 && (line[name_end - 1] == ' ' || line[name_end - 1] == '\t')) {
      name_end--;
    }
    if (!ascii_case_insensitive_equal(line, name_end, "Content-Length")) {
      continue;
    }
    if (found) {
      return -1;
    }
    size_t value_start = colon + 1;
    while (value_start < line_length &&
           (line[value_start] == ' ' || line[value_start] == '\t')) {
      value_start++;
    }
    size_t value_end = line_length;
    while (value_end > value_start &&
           (line[value_end - 1] == ' ' || line[value_end - 1] == '\t')) {
      value_end--;
    }
    if (value_end == value_start) {
      return -1;
    }
    size_t parsed = 0;
    for (size_t i = value_start; i < value_end; i++) {
      if (line[i] < '0' || line[i] > '9') {
        return -1;
      }
      parsed = parsed * 10 + (size_t)(line[i] - '0');
      if (parsed > HEAD_CAP) {
        return -1;
      }
    }
    found = 1;
    value = parsed;
  }
  *declared = found ? value : 0;
  return 0;
}

/* Extract the request target from a complete head, into `path` when it fits. */
static int request_path(const Conn *conn, char *path, size_t capacity) {
  size_t i = 0;
  const unsigned char *head = conn->head;
  size_t length = conn->head_length;
  /* Skip the method token. */
  while (i < length && head[i] != ' ') {
    i++;
  }
  i++;
  size_t start = i;
  while (i < length && head[i] != ' ' && head[i] != '\r' && head[i] != '\n') {
    i++;
  }
  size_t size = i - start;
  if (start + size > length || size + 1 > capacity) {
    return -1;
  }
  memcpy(path, head + start, size);
  path[size] = '\0';
  return 0;
}

/* Emit the completed /rest record and its fixed 201 response, keeping the connection alive. */
static void finish_rest(int index) {
  Conn *conn = &conns[index];
  emit("REST %d %d %s %.*s\n", conn->accept_id, conn->ordinal, conn->rest_method,
       (int)conn->rest_expected, (const char *)conn->head);
  if (send_all(conn->fd, rest_response, sizeof rest_response - 1) != 0) {
    close_conn(index, 1);
    return;
  }
  conn->state = CONN_READING_HEAD;
  conn->head_length = 0;
  conn->rest_expected = 0;
  conn->rest_method[0] = '\0';
}

/* Handle the head of a /rest request: emit its REQUEST row, parse Content-Length, preserve any
 * trailing body bytes already read, and either finish immediately or wait for the rest. */
static void handle_rest(int index, const char *method, size_t head_end) {
  Conn *conn = &conns[index];
  conn->ordinal += 1;
  emit("REQUEST %d %d /rest\n", conn->accept_id, conn->ordinal);
  size_t declared = 0;
  if (parse_rest_content_length(conn, head_end, &declared) != 0) {
    close_conn(index, 1);
    return;
  }
  if (conn->head_length < head_end) {
    close_conn(index, 1);
    return;
  }
  size_t trailing = conn->head_length - head_end;
  if (trailing > declared) {
    close_conn(index, 1);
    return;
  }
  memmove(conn->head, conn->head + head_end, trailing);
  conn->head_length = trailing;
  conn->rest_expected = declared;
  size_t method_length = strlen(method);
  if (method_length + 1 > sizeof conn->rest_method) {
    close_conn(index, 1);
    return;
  }
  memcpy(conn->rest_method, method, method_length + 1);
  if (trailing == declared) {
    finish_rest(index);
  } else {
    conn->state = CONN_REST_BODY;
  }
}

/* Read the remaining declared /rest body bytes and finish once complete. */
static void read_rest_body(int index) {
  Conn *conn = &conns[index];
  while (conn->head_length < conn->rest_expected) {
    size_t remaining = conn->rest_expected - conn->head_length;
    ssize_t got = recv(conn->fd, conn->head + conn->head_length, remaining, MSG_DONTWAIT);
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
  }
  finish_rest(index);
}

/* Prepare the deterministic chunked /large body into the connection's output buffer. */
static void build_large_body(Conn *conn) {
  size_t offset = 0;
  for (size_t chunk_index = 0; chunk_index < LARGE_CHUNK_COUNT; chunk_index++) {
    char header[32];
    int header_length = snprintf(header, sizeof header, "%x\r\n", LARGE_CHUNK_SIZE);
    if (header_length <= 0) {
      break;
    }
    memcpy(conn->large_out + offset, header, (size_t)header_length);
    offset += (size_t)header_length;
    for (size_t j = 0; j < LARGE_CHUNK_SIZE; j++) {
      size_t position = chunk_index * LARGE_CHUNK_SIZE + j;
      conn->large_out[offset++] = (unsigned char)(position % 251u);
    }
    conn->large_out[offset++] = '\r';
    conn->large_out[offset++] = '\n';
  }
  memcpy(conn->large_out + offset, "0\r\n\r\n", 5);
  offset += 5;
  conn->large_len = offset;
  conn->large_off = 0;
}

/* Write as much of the /large body as the socket accepts without blocking. */
static void advance_large(int index) {
  Conn *conn = &conns[index];
  while (conn->large_off < conn->large_len) {
    ssize_t sent = send(conn->fd, conn->large_out + conn->large_off,
                        conn->large_len - conn->large_off,
                        MSG_NOSIGNAL | MSG_DONTWAIT);
    if (sent > 0) {
      conn->large_off += (size_t)sent;
      continue;
    }
    if (sent < 0 && errno == EINTR) {
      continue;
    }
    if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      return;
    }
    close_conn(index, 1);
    return;
  }
  conn->state = CONN_READING_HEAD;
  conn->head_length = 0;
  conn->large_len = 0;
  conn->large_off = 0;
}

static void handle_request(int index, const char *path) {
  Conn *conn = &conns[index];
  conn->ordinal += 1;
  emit("REQUEST %d %d %s\n", conn->accept_id, conn->ordinal, path);
  if (strcmp(path, "/streamed") == 0) {
    if (send_all(conn->fd, streamed_head, sizeof streamed_head - 1) != 0 ||
        send_all(conn->fd, streamed_first_chunk, sizeof streamed_first_chunk - 1) != 0) {
      close_conn(index, 1);
      return;
    }
    conn->state = CONN_STREAMED_GATED;
  } else if (strcmp(path, "/fixed") == 0) {
    if (send_all(conn->fd, fixed_response, sizeof fixed_response - 1) != 0) {
      close_conn(index, 1);
      return;
    }
    conn->state = CONN_READING_HEAD;
    conn->head_length = 0;
  } else if (strcmp(path, "/abandon") == 0) {
    if (send_all(conn->fd, streamed_head, sizeof streamed_head - 1) != 0 ||
        send_all(conn->fd, streamed_first_chunk, sizeof streamed_first_chunk - 1) != 0) {
      close_conn(index, 1);
      return;
    }
    conn->state = CONN_ABANDONED;
  } else if (strcmp(path, "/large") == 0) {
    if (send_all(conn->fd, large_head, sizeof large_head - 1) != 0) {
      close_conn(index, 1);
      return;
    }
    build_large_body(conn);
    conn->state = CONN_LARGE_WRITING;
    advance_large(index);
  } else if (strcmp(path, "/hold-a") == 0 || strcmp(path, "/hold-b") == 0) {
    conn->state = CONN_HELD;
    conn->hold_route = path[6] == 'a' ? 1 : 2;
  } else {
    if (send_all(conn->fd, not_found_response, sizeof not_found_response - 1) != 0) {
      close_conn(index, 1);
      return;
    }
    conn->state = CONN_READING_HEAD;
    conn->head_length = 0;
  }
}

/* Send every currently withheld /hold-a or /hold-b response. */
static void release_held(void) {
  for (int i = 0; i < MAX_CONNS; i++) {
    Conn *conn = &conns[i];
    if (conn->fd < 0 || conn->state != CONN_HELD) {
      continue;
    }
    const char *response = conn->hold_route == 1 ? hold_a_response : hold_b_response;
    size_t length =
        conn->hold_route == 1 ? sizeof hold_a_response - 1 : sizeof hold_b_response - 1;
    if (send_all(conn->fd, response, length) != 0) {
      close_conn(i, 1);
      continue;
    }
    emit("RELEASED %d\n", conn->accept_id);
    conn->state = CONN_READING_HEAD;
    conn->head_length = 0;
    conn->hold_route = 0;
  }
}

/* Read available request bytes for a head-reading connection. */
static void read_head(int index) {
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
    /* Look for the end of the head. */
    for (size_t i = 3; i < conn->head_length; i++) {
      if (conn->head[i - 3] == '\r' && conn->head[i - 2] == '\n' &&
          conn->head[i - 1] == '\r' && conn->head[i] == '\n') {
        char path[512];
        if (request_path(conn, path, sizeof path) != 0) {
          close_conn(index, 1);
          return;
        }
        if (strcmp(path, "/rest") == 0) {
          char method[32];
          if (request_method(conn, method, sizeof method) != 0) {
            close_conn(index, 1);
            return;
          }
          handle_rest(index, method, i + 1);
          return;
        }
        /* Requests in this contract carry no body; discard any head bytes after the head. */
        conn->head_length = 0;
        handle_request(index, path);
        return;
      }
    }
  }
}

/* Consume bytes on a connection that is waiting for a withheld response or a gated chunk,
 * closing it when the client tears it down. */
static void drain_teardown(int index) {
  Conn *conn = &conns[index];
  unsigned char scratch[256];
  for (;;) {
    ssize_t got = recv(conn->fd, scratch, sizeof scratch, MSG_DONTWAIT);
    if (got > 0) {
      continue;
    }
    if (got == 0) {
      close_conn(index, 1);
      return;
    }
    if (errno == EINTR) {
      continue;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
      return;
    }
    close_conn(index, 1);
    return;
  }
}

/* Advance one gated /streamed exchange after a NEXT credit. */
static void advance_gated(int index) {
  Conn *conn = &conns[index];
  if (send_all(conn->fd, streamed_second_chunk, sizeof streamed_second_chunk - 1) != 0 ||
      send_all(conn->fd, streamed_trailer, sizeof streamed_trailer - 1) != 0) {
    close_conn(index, 1);
    return;
  }
  conn->state = CONN_READING_HEAD;
  conn->head_length = 0;
}

int main(void) {
  signal(SIGPIPE, SIG_IGN);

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
  if (listen(listener, 16) != 0) {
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
    conns[i].state = CONN_READING_HEAD;
    conns[i].hold_route = 0;
    conns[i].head_length = 0;
    conns[i].rest_method[0] = '\0';
    conns[i].rest_expected = 0;
    conns[i].large_len = 0;
    conns[i].large_off = 0;
  }

  int stdin_open = 1;
  char stdin_buffer[512];
  size_t stdin_length = 0;

  for (;;) {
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
      fds[count].events = conns[i].state == CONN_LARGE_WRITING ? POLLOUT : POLLIN;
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
      return 1;
    }

    int release_pending = 0;
    int next_pending = 0;

    for (nfds_t k = 0; k < count; k++) {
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
            if (slot < 0) {
              close(fd);
            } else {
              conns[slot].fd = fd;
              conns[slot].accept_id = next_accept_id++;
              conns[slot].ordinal = 0;
              conns[slot].state = CONN_READING_HEAD;
              conns[slot].hold_route = 0;
              conns[slot].head_length = 0;
              conns[slot].large_len = 0;
              conns[slot].large_off = 0;
              emit("ACCEPT %d\n", conns[slot].accept_id);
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
              if (size == 4 && memcmp(stdin_buffer + start, "NEXT", 4) == 0) {
                next_pending += 1;
              } else if (size == 7 && memcmp(stdin_buffer + start, "RELEASE", 7) == 0) {
                release_pending = 1;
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
        ConnState state = conns[target].state;
        if (revents & (POLLERR | POLLNVAL)) {
          close_conn(target, 1);
          continue;
        }
        if (state == CONN_READING_HEAD) {
          if (revents & (POLLIN | POLLHUP)) {
            read_head(target);
          }
        } else if (state == CONN_REST_BODY) {
          if (revents & (POLLIN | POLLHUP)) {
            read_rest_body(target);
          }
        } else if (state == CONN_LARGE_WRITING) {
          if (revents & POLLOUT) {
            advance_large(target);
          } else if (revents & POLLHUP) {
            close_conn(target, 1);
          }
        } else {
          if (revents & POLLIN) {
            drain_teardown(target);
          } else if (revents & POLLHUP) {
            close_conn(target, 1);
          }
        }
      }
    }

    if (release_pending) {
      release_held();
    }
    if (next_pending) {
      next_credit += next_pending;
    }

    /* A NEXT line is global credit; release one gated exchange at a time. */
    for (int i = 0; i < MAX_CONNS && next_credit > 0; i++) {
      if (conns[i].fd >= 0 && conns[i].state == CONN_STREAMED_GATED) {
        next_credit -= 1;
        advance_gated(i);
      }
    }
  }
}
