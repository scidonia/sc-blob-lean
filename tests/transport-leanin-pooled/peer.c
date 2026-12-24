/*
 * The scripted loopback peer for the pooled LeanIn transport contract.
 *
 * It binds only 127.0.0.1 on an ephemeral port and prints `PORT <n>` on startup. It serves
 * keep-alive HTTP/1.1 connections and reports structured events on standard output:
 *
 *   ACCEPT <acceptId>
 *   REQUEST <acceptId> <ordinal> <path>
 *   CLOSED <acceptId>
 *
 * Routes:
 *   /streamed  chunked 200: chunk "hello", then waits for a `NEXT` line on standard input
 *              before sending chunk " world", trailer `X-Trailer: yes` and the terminal chunk;
 *              the connection stays open for keep-alive unless the client closes it.
 *   /fixed     200 with Content-Length 5 and body "hello"; keep-alive.
 *   /abandon   chunked 200 with chunk "hello", then reports `CLOSED <acceptId>` when the client
 *              tears the connection down; the peer keeps running to serve a later accept.
 *   /large     chunked 200 with a deterministic 65536-byte body in 64 chunks of 1024 bytes,
 *              byte i equal to (i mod 251); keep-alive after a completed read, and a client
 *              teardown during the write closes only that connection so the peer keeps running.
 *
 * Synchronisation is purely event-driven through poll(2) over the listening socket, the active
 * connection and standard input; no sleep or elapsed-time assumption steers a response.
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
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define HEAD_CAP 65536u
#define MAX_CONNS 8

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

#define LARGE_CHUNK_SIZE 1024u
#define LARGE_CHUNK_COUNT 64u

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

static int send_large_body(int fd) {
  for (size_t chunk_index = 0; chunk_index < LARGE_CHUNK_COUNT; chunk_index++) {
    char header[32];
    int header_length = snprintf(header, sizeof header, "%x\r\n", LARGE_CHUNK_SIZE);
    if (header_length <= 0) {
      return -1;
    }
    unsigned char payload[LARGE_CHUNK_SIZE];
    for (size_t j = 0; j < LARGE_CHUNK_SIZE; j++) {
      size_t offset = chunk_index * LARGE_CHUNK_SIZE + j;
      payload[j] = (unsigned char)(offset % 251u);
    }
    if (send_all(fd, header, (size_t)header_length) != 0 ||
        send_all(fd, payload, sizeof payload) != 0 ||
        send_all(fd, "\r\n", 2) != 0) {
      return -1;
    }
  }
  return send_all(fd, "0\r\n\r\n", 5);
}

typedef enum {
  CONN_READING_HEAD,
  CONN_STREAMED_GATED,
  CONN_ABANDONED
} ConnState;

typedef struct {
  int fd;
  int accept_id;
  int ordinal;
  ConnState state;
  unsigned char head[HEAD_CAP];
  size_t head_length;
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
  conn->head_length = 0;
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

static void handle_request(Conn *conn, const char *path) {
  conn->ordinal += 1;
  emit("REQUEST %d %d %s\n", conn->accept_id, conn->ordinal, path);
  if (strcmp(path, "/streamed") == 0) {
    if (send_all(conn->fd, streamed_head, sizeof streamed_head - 1) != 0 ||
        send_all(conn->fd, streamed_first_chunk, sizeof streamed_first_chunk - 1) != 0) {
      close_conn((int)(conn - conns), 1);
      return;
    }
    conn->state = CONN_STREAMED_GATED;
  } else if (strcmp(path, "/fixed") == 0) {
    if (send_all(conn->fd, fixed_response, sizeof fixed_response - 1) != 0) {
      close_conn((int)(conn - conns), 1);
      return;
    }
    conn->state = CONN_READING_HEAD;
    conn->head_length = 0;
  } else if (strcmp(path, "/abandon") == 0) {
    if (send_all(conn->fd, streamed_head, sizeof streamed_head - 1) != 0 ||
        send_all(conn->fd, streamed_first_chunk, sizeof streamed_first_chunk - 1) != 0) {
      close_conn((int)(conn - conns), 1);
      return;
    }
    conn->state = CONN_ABANDONED;
  } else if (strcmp(path, "/large") == 0) {
    if (send_all(conn->fd, large_head, sizeof large_head - 1) != 0 ||
        send_large_body(conn->fd) != 0) {
      close_conn((int)(conn - conns), 1);
      return;
    }
    conn->state = CONN_READING_HEAD;
    conn->head_length = 0;
  } else {
    if (send_all(conn->fd, not_found_response, sizeof not_found_response - 1) != 0) {
      close_conn((int)(conn - conns), 1);
      return;
    }
    conn->state = CONN_READING_HEAD;
    conn->head_length = 0;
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
                       sizeof conn->head - conn->head_length, 0);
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
        /* Requests in this contract carry no body; discard any head bytes after the head. */
        conn->head_length = 0;
        handle_request(conn, path);
        return;
      }
    }
  }
}

/* Advance one gated /streamed exchange. The rest of the body is released only after a NEXT
 * control line; a client teardown closes the connection and is reported. */
static void advance_gated(int index) {
  Conn *conn = &conns[index];
  if (next_credit > 0) {
    next_credit -= 1;
    if (send_all(conn->fd, streamed_second_chunk, sizeof streamed_second_chunk - 1) != 0 ||
        send_all(conn->fd, streamed_trailer, sizeof streamed_trailer - 1) != 0) {
      close_conn(index, 1);
      return;
    }
    conn->state = CONN_READING_HEAD;
    conn->head_length = 0;
  }
}

/* Detect client teardown on an abandoned exchange. */
static void check_abandoned(int index) {
  Conn *conn = &conns[index];
  unsigned char scratch[256];
  for (;;) {
    ssize_t got = recv(conn->fd, scratch, sizeof scratch, 0);
    if (got > 0) {
      /* Unexplained request bytes on an abandoned exchange are ignored; keep watching. */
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
    conns[i].state = CONN_READING_HEAD;
    conns[i].head_length = 0;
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
      short events = POLLIN;
      if (conns[i].state == CONN_STREAMED_GATED && next_credit > 0) {
        events |= POLLOUT;
      }
      fds[count].events = events;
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
              conns[slot].head_length = 0;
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
                next_credit += 1;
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
        } else if (state == CONN_ABANDONED) {
          check_abandoned(target);
        } else if (state == CONN_STREAMED_GATED) {
          if (revents & POLLHUP) {
            close_conn(target, 1);
          } else if (revents & POLLIN) {
            /* Client sent more bytes while gated; not expected, but inspect teardown. */
            unsigned char scratch[64];
            ssize_t got = recv(conns[target].fd, scratch, sizeof scratch, 0);
            if (got == 0) {
              close_conn(target, 1);
            }
          }
        }
      }
    }

    /* A NEXT line is global credit; release one gated exchange at a time. */
    for (int i = 0; i < MAX_CONNS; i++) {
      if (conns[i].fd >= 0 && conns[i].state == CONN_STREAMED_GATED && next_credit > 0) {
        advance_gated(i);
      }
    }
  }
}
