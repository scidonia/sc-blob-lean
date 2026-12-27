/*
 * The scripted loopback HTTP/2 prior-knowledge peer for the async LeanIn transport contract.
 *
 * Usage: h2c_peer [simple|hold-two|coalesce]
 * or set H2C_PEER_MODE to one of those names. The argument takes precedence over the environment,
 * and `simple` is the default. Plaintext h2c only; no TLS.
 *
 * It binds only 127.0.0.1 on an ephemeral port and prints `PORT <n>` on startup. Once a
 * connection's 24-octet client preface is validated it sends an empty server SETTINGS frame and
 * acknowledges the client's SETTINGS; received frames are checked against the 16,384-octet default
 * maximum frame size, and the default 65,535-octet flow-control window covers the small response
 * bodies. Recorded events on standard output:
 *
 *   ACCEPT <connId>
 *   HEADERS <connId> <streamId>
 *   PING_ACK <connId>
 *   CLOSED <connId>
 *
 * Modes:
 *   simple    respond to each request HEADERS immediately with a 200 HEADERS block (minimal HPACK
 *             static `:status: 200`, octet 0x88, END_HEADERS) and one DATA frame carrying
 *             END_STREAM and the ASCII body "stream-<streamId>-body".
 *   hold-two  wait until two request HEADERS have arrived on a connection, then respond to both
 *             streams with the same 200 HEADERS and per-stream body as simple mode. This lets a
 *             caller observe two multiplexed streams in flight on one connection before either
 *             response is written.
 *   coalesce  respond to each request HEADERS with one write carrying the 200 HEADERS, two DATA
 *             frames in order (payload "alpha" with no flags, then payload "omega" with
 *             END_STREAM), and a PING frame carrying the 8-octet payload "coalesce". When the
 *             client acknowledges the PING the peer prints `PING_ACK <connId>`, a barrier after
 *             the queued response frames. The combined body is "alphaomega"; with a configured
 *             coalesceChunkSize of at least 10 the client may deliver one piece, and with the
 *             default it delivers the two 5-octet pieces.
 *
 * Synchronisation is event-driven through poll(2) over the listening socket and active
 * connections; no sleep or elapsed-time assumption steers a response.
 */

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define MAX_CONNS 16
#define READ_CAP 262144u
#define MAX_PENDING_STREAMS 16
#define H2_MAX_FRAME_LEN 16384u

#define FRAME_DATA 0x0u
#define FRAME_HEADERS 0x1u
#define FRAME_PRIORITY 0x2u
#define FRAME_RST_STREAM 0x3u
#define FRAME_SETTINGS 0x4u
#define FRAME_PING 0x6u
#define FRAME_GOAWAY 0x7u
#define FRAME_WINDOW_UPDATE 0x8u
#define FRAME_CONTINUATION 0x9u

#define FLAG_END_STREAM 0x1u
#define FLAG_ACK 0x1u
#define FLAG_END_HEADERS 0x4u

static const unsigned char h2_preface[] = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

typedef enum {
  MODE_SIMPLE,
  MODE_HOLD_TWO,
  MODE_COALESCE
} PeerMode;

typedef struct {
  int fd;
  int conn_id;
  int preface_done;
  int header_stream;
  unsigned char buf[READ_CAP];
  size_t length;
  uint32_t pending[MAX_PENDING_STREAMS];
  size_t pending_count;
} H2Conn;

static H2Conn conns[MAX_CONNS];
static int next_conn_id = 1;
static PeerMode peer_mode = MODE_SIMPLE;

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

/* Encode one HTTP/2 frame into `out`; returns the encoded frame size (9 + length). */
static size_t encode_frame(unsigned char *out, uint32_t length, unsigned char type,
                           unsigned char flags, uint32_t stream_id,
                           const unsigned char *payload) {
  out[0] = (unsigned char)((length >> 16) & 0xffu);
  out[1] = (unsigned char)((length >> 8) & 0xffu);
  out[2] = (unsigned char)(length & 0xffu);
  out[3] = type;
  out[4] = flags;
  out[5] = (unsigned char)((stream_id >> 24) & 0x7fu);
  out[6] = (unsigned char)((stream_id >> 16) & 0xffu);
  out[7] = (unsigned char)((stream_id >> 8) & 0xffu);
  out[8] = (unsigned char)(stream_id & 0xffu);
  if (length > 0 && payload != NULL) {
    memcpy(out + 9, payload, length);
  }
  return 9 + (size_t)length;
}

static void close_conn(int index, int report) {
  H2Conn *conn = &conns[index];
  if (conn->fd < 0) {
    return;
  }
  if (report) {
    emit("CLOSED %d\n", conn->conn_id);
  }
  close(conn->fd);
  conn->fd = -1;
  conn->conn_id = 0;
  conn->preface_done = 0;
  conn->header_stream = -1;
  conn->length = 0;
  conn->pending_count = 0;
}

static int send_server_settings(H2Conn *conn) {
  unsigned char frame[9];
  encode_frame(frame, 0, FRAME_SETTINGS, 0, 0, NULL);
  return send_all(conn->fd, frame, sizeof frame);
}

static int send_settings_ack(H2Conn *conn) {
  unsigned char frame[9];
  encode_frame(frame, 0, FRAME_SETTINGS, FLAG_ACK, 0, NULL);
  return send_all(conn->fd, frame, sizeof frame);
}

/* One 200 response: HEADERS (HPACK static `:status: 200`) and one END_STREAM DATA frame carrying
 * the ASCII body "stream-<streamId>-body". */
static int respond_simple(H2Conn *conn, uint32_t stream_id) {
  unsigned char body[64];
  int body_length = snprintf((char *)body, sizeof body, "stream-%llu-body",
                             (unsigned long long)stream_id);
  if (body_length <= 0 || (size_t)body_length >= sizeof body) {
    return 0;
  }
  unsigned char frames[128];
  size_t offset = 0;
  unsigned char status200 = 0x88;
  offset += encode_frame(frames + offset, 1, FRAME_HEADERS, FLAG_END_HEADERS, stream_id,
                         &status200);
  offset += encode_frame(frames + offset, (uint32_t)body_length, FRAME_DATA, FLAG_END_STREAM,
                         stream_id, body);
  if (send_all(conn->fd, frames, offset) != 0) {
    return 0;
  }
  return 1;
}

/* One coalesce response written as a single stream of frames: 200 HEADERS, DATA "alpha" with no
 * flags, DATA "omega" with END_STREAM, then a PING with the 8-octet payload "coalesce". */
static int respond_coalesce(H2Conn *conn, uint32_t stream_id) {
  static const unsigned char first[] = "alpha";
  static const unsigned char second[] = "omega";
  static const unsigned char ping_payload[] = "coalesce";
  unsigned char frames[256];
  size_t offset = 0;
  unsigned char status200 = 0x88;
  offset += encode_frame(frames + offset, 1, FRAME_HEADERS, FLAG_END_HEADERS, stream_id,
                         &status200);
  offset += encode_frame(frames + offset, 5, FRAME_DATA, 0, stream_id, first);
  offset += encode_frame(frames + offset, 5, FRAME_DATA, FLAG_END_STREAM, stream_id, second);
  offset += encode_frame(frames + offset, 8, FRAME_PING, 0, 0, ping_payload);
  if (send_all(conn->fd, frames, offset) != 0) {
    return 0;
  }
  return 1;
}

static int accept_request(H2Conn *conn, uint32_t stream_id) {
  emit("HEADERS %d %llu\n", conn->conn_id, (unsigned long long)stream_id);
  if (peer_mode == MODE_COALESCE) {
    return respond_coalesce(conn, stream_id);
  }
  if (peer_mode == MODE_HOLD_TWO) {
    for (size_t i = 0; i < conn->pending_count; i++) {
      if (conn->pending[i] == stream_id) {
        return 1;
      }
    }
    if (conn->pending_count < MAX_PENDING_STREAMS) {
      conn->pending[conn->pending_count++] = stream_id;
    }
    if (conn->pending_count >= 2) {
      uint32_t ready[MAX_PENDING_STREAMS];
      size_t count = conn->pending_count;
      memcpy(ready, conn->pending, count * sizeof(uint32_t));
      conn->pending_count = 0;
      for (size_t i = 0; i < count; i++) {
        if (!respond_simple(conn, ready[i])) {
          return 0;
        }
      }
    }
    return 1;
  }
  return respond_simple(conn, stream_id);
}

static int handle_frame(H2Conn *conn, unsigned char type, unsigned char flags,
                        uint32_t stream_id, const unsigned char *payload,
                        size_t payload_len) {
  switch (type) {
    case FRAME_SETTINGS: {
      if (flags & FLAG_ACK) {
        return 1;
      }
      if (payload_len % 6 != 0) {
        return 0;
      }
      return send_settings_ack(conn) == 0;
    }
    case FRAME_PING: {
      if (payload_len != 8) {
        return 0;
      }
      if (flags & FLAG_ACK) {
        emit("PING_ACK %d\n", conn->conn_id);
        return 1;
      }
      unsigned char reply[17];
      encode_frame(reply, 8, FRAME_PING, FLAG_ACK, 0, payload);
      return send_all(conn->fd, reply, sizeof reply) == 0;
    }
    case FRAME_HEADERS: {
      if (stream_id == 0) {
        return 0;
      }
      if (flags & FLAG_END_HEADERS) {
        return accept_request(conn, stream_id);
      }
      if (conn->header_stream >= 0) {
        return 0;
      }
      conn->header_stream = (int)stream_id;
      return 1;
    }
    case FRAME_CONTINUATION: {
      if (conn->header_stream < 0 || (uint32_t)conn->header_stream != stream_id) {
        return 0;
      }
      if (flags & FLAG_END_HEADERS) {
        uint32_t id = (uint32_t)conn->header_stream;
        conn->header_stream = -1;
        return accept_request(conn, id);
      }
      return 1;
    }
    case FRAME_RST_STREAM: {
      size_t kept = 0;
      for (size_t i = 0; i < conn->pending_count; i++) {
        if (conn->pending[i] != stream_id) {
          conn->pending[kept++] = conn->pending[i];
        }
      }
      conn->pending_count = kept;
      return 1;
    }
    case FRAME_DATA:
    case FRAME_PRIORITY:
    case FRAME_WINDOW_UPDATE:
    case FRAME_GOAWAY:
    default:
      return 1;
  }
}

/* Consume as many complete frames as the connection buffer holds. Returns 0 when the connection
 * was closed or failed. */
static int process_buffer(int index) {
  H2Conn *conn = &conns[index];
  for (;;) {
    if (!conn->preface_done) {
      size_t preface_length = sizeof h2_preface - 1;
      if (conn->length < preface_length) {
        return 1;
      }
      if (memcmp(conn->buf, h2_preface, preface_length) != 0) {
        return 0;
      }
      conn->preface_done = 1;
      memmove(conn->buf, conn->buf + preface_length, conn->length - preface_length);
      conn->length -= preface_length;
      if (send_server_settings(conn) != 0) {
        return 0;
      }
      continue;
    }
    if (conn->length < 9) {
      return 1;
    }
    uint32_t length = ((uint32_t)conn->buf[0] << 16) | ((uint32_t)conn->buf[1] << 8) |
                      (uint32_t)conn->buf[2];
    unsigned char type = conn->buf[3];
    unsigned char flags = conn->buf[4];
    uint32_t stream_id =
        (((uint32_t)conn->buf[5] << 24) | ((uint32_t)conn->buf[6] << 16) |
         ((uint32_t)conn->buf[7] << 8) | (uint32_t)conn->buf[8]) &
        0x7fffffffu;
    if (length > H2_MAX_FRAME_LEN) {
      return 0;
    }
    if (conn->length < 9 + (size_t)length) {
      return 1;
    }
    if (!handle_frame(conn, type, flags, stream_id, conn->buf + 9, length)) {
      return 0;
    }
    size_t consumed = 9 + (size_t)length;
    memmove(conn->buf, conn->buf + consumed, conn->length - consumed);
    conn->length -= consumed;
  }
}

static void read_conn(int index) {
  H2Conn *conn = &conns[index];
  for (;;) {
    if (conn->length >= sizeof conn->buf) {
      close_conn(index, 1);
      return;
    }
    ssize_t got = recv(conn->fd, conn->buf + conn->length,
                       sizeof conn->buf - conn->length, MSG_DONTWAIT);
    if (got > 0) {
      conn->length += (size_t)got;
      if (!process_buffer(index)) {
        close_conn(index, 1);
        return;
      }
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

static int parse_mode(const char *name, PeerMode *out) {
  if (strcmp(name, "simple") == 0) {
    *out = MODE_SIMPLE;
    return 1;
  }
  if (strcmp(name, "hold-two") == 0) {
    *out = MODE_HOLD_TWO;
    return 1;
  }
  if (strcmp(name, "coalesce") == 0) {
    *out = MODE_COALESCE;
    return 1;
  }
  return 0;
}

int main(int argc, char **argv) {
  signal(SIGPIPE, SIG_IGN);

  const char *mode_name = getenv("H2C_PEER_MODE");
  if (argc > 1) {
    mode_name = argv[1];
  }
  if (mode_name == NULL) {
    mode_name = "simple";
  }
  if (!parse_mode(mode_name, &peer_mode)) {
    fprintf(stderr, "unknown h2c peer mode: %s\n", mode_name);
    return 1;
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
    conns[i].conn_id = 0;
    conns[i].preface_done = 0;
    conns[i].header_stream = -1;
    conns[i].length = 0;
    conns[i].pending_count = 0;
  }

  for (;;) {
    struct pollfd fds[1 + MAX_CONNS];
    int map[1 + MAX_CONNS];
    nfds_t count = 0;

    fds[count].fd = listener;
    fds[count].events = POLLIN;
    fds[count].revents = 0;
    map[count] = -2;
    count++;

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
              conns[slot].conn_id = next_conn_id++;
              conns[slot].preface_done = 0;
              conns[slot].header_stream = -1;
              conns[slot].length = 0;
              conns[slot].pending_count = 0;
              emit("ACCEPT %d\n", conns[slot].conn_id);
            }
          }
        }
      } else if (target >= 0 && target < MAX_CONNS && conns[target].fd >= 0) {
        if (revents & (POLLERR | POLLNVAL)) {
          close_conn(target, 1);
        } else if (revents & POLLIN) {
          read_conn(target);
        } else if (revents & POLLHUP) {
          close_conn(target, 1);
        }
      }
    }
  }
}
