/*
 * The scripted loopback peer for the GCS pre-created-bucket contract (GCS5/GCS6).
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, serves one request per connection
 * in a loop until killed, and closes each connection after its response. It never resolves a
 * name and contacts no public network.
 *
 * Usage: gcs-peer created|missing <log-path> <bucket>
 *
 * Each request is recorded in <log-path> as one `REQUEST <METHOD> <TARGET>` line, never headers,
 * Authorization, or credentials.
 *
 * Modes:
 *   created  a pre-existing bucket: HEAD /<bucket> answers 200, PUT /<bucket> (create bucket)
 *            answers 400 InvalidArgument, PUT /<bucket>/benchmark-object.bin stores the request
 *            body, and GET /<bucket>/benchmark-object.bin returns it with its exact length.
 *   missing  an absent bucket: HEAD /<bucket> answers a bodyless 404 Not Found, and every other
 *            request answers 200 with an empty body (so a base implementation that creates the
 *            bucket proceeds past creation).
 */

#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <signal.h>
#include <stddef.h>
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

static unsigned char g_stored[BODY_CAP];
static unsigned char g_discard[BODY_CAP];
static size_t g_stored_length = 0;

static FILE *g_log = NULL;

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

/* The request line's method and target. The caller supplies fixed-size buffers. */
static int request_line(const unsigned char *head, size_t head_length,
                        char *method, size_t method_capacity,
                        char *target, size_t target_capacity) {
  char copy[HEAD_CAP + 1];
  if (head_length > HEAD_CAP)
    return -1;
  memcpy(copy, head, head_length);
  copy[head_length] = '\0';
  char *end = strstr(copy, "\r\n");
  if (end == NULL)
    return -1;
  *end = '\0';
  char format[64];
  int written = snprintf(format, sizeof format, "%%%ds %%%ds",
                         (int)(method_capacity - 1), (int)(target_capacity - 1));
  if (written < 0 || (size_t)written >= sizeof format)
    return -1;
  return sscanf(copy, format, method, target) == 2 ? 0 : -1;
}

static int send_response(int fd, int status, const char *reason,
                         const char *content_type,
                         const unsigned char *body, size_t body_length) {
  char head[512];
  int written = snprintf(head, sizeof head,
                         "HTTP/1.1 %d %s\r\n"
                         "Connection: close\r\n"
                         "Content-Type: %s\r\n"
                         "Content-Length: %zu\r\n\r\n",
                         status, reason, content_type, body_length);
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)written) != 0)
    return -1;
  if (body_length > 0 && send_all(fd, body, body_length) != 0)
    return -1;
  return 0;
}

static int send_error(int fd, int status, const char *reason,
                      const char *code, const char *message) {
  char body[512];
  int written = snprintf(body, sizeof body,
                         "<Error><Code>%s</Code><Message>%s</Message></Error>",
                         code, message);
  if (written < 0 || (size_t)written >= sizeof body)
    return -1;
  return send_response(fd, status, reason, "application/xml",
                       (const unsigned char *)body, (size_t)written);
}

/* Consume the declared request body (absent Content-Length means none). When store is set the
 * body is retained for the later verification GET. */
static int read_body(int fd, const unsigned char *buffer, size_t head_length,
                     size_t have, int store, size_t *body_length) {
  long declared = declared_length(buffer, head_length);
  if (declared < 0)
    declared = 0;
  if ((size_t)declared > sizeof g_stored)
    return -1;
  unsigned char *destination = store ? g_stored : g_discard;
  size_t received = 0;
  size_t available = have - head_length;
  if (available > (size_t)declared)
    available = (size_t)declared;
  memcpy(destination, buffer + head_length, available);
  received = available;
  while (received < (size_t)declared) {
    ssize_t got = recv(fd, destination + received, (size_t)declared - received, 0);
    if (got <= 0)
      return -1;
    received += (size_t)got;
  }
  *body_length = received;
  return 0;
}

static int serve_request(int fd, const unsigned char *buffer, size_t head_length,
                         size_t have, int created, const char *bucket) {
  char method[16];
  char target[2048];
  if (request_line(buffer, head_length, method, sizeof method, target,
                   sizeof target) != 0)
    return send_error(fd, 400, "Bad Request", "InvalidRequest",
                      "the request line is malformed");

  if (g_log != NULL) {
    fprintf(g_log, "REQUEST %s %s\n", method, target);
    fflush(g_log);
  }

  char path[2048];
  size_t target_length = strlen(target);
  size_t path_length = 0;
  while (path_length < target_length && target[path_length] != '?' &&
         path_length + 1 < sizeof path) {
    path[path_length] = target[path_length];
    path_length++;
  }
  path[path_length] = '\0';

  char bucket_path[1024];
  int bucket_written = snprintf(bucket_path, sizeof bucket_path, "/%s", bucket);
  if (bucket_written < 0 || (size_t)bucket_written >= sizeof bucket_path)
    return send_error(fd, 500, "Internal Server Error", "InternalError",
                      "bucket name is too long");
  char object_path[1152];
  int object_written = snprintf(object_path, sizeof object_path,
                                "/%s/benchmark-object.bin", bucket);
  if (object_written < 0 || (size_t)object_written >= sizeof object_path)
    return send_error(fd, 500, "Internal Server Error", "InternalError",
                      "object path is too long");

  size_t body_length = 0;
  if (created) {
    if (strcmp(method, "HEAD") == 0 && strcmp(path, bucket_path) == 0)
      return send_response(fd, 200, "OK", "application/xml", NULL, 0);
    if (strcmp(method, "PUT") == 0 && strcmp(path, bucket_path) == 0)
      return send_error(fd, 400, "Bad Request", "InvalidArgument",
                        "Bucket creation requires a project id");
    if (strcmp(method, "PUT") == 0 && strcmp(path, object_path) == 0) {
      if (read_body(fd, buffer, head_length, have, 1, &body_length) != 0)
        return send_error(fd, 400, "Bad Request", "InvalidRequest",
                          "the PUT body is missing or too large");
      g_stored_length = body_length;
      return send_response(fd, 200, "OK", "application/octet-stream", NULL, 0);
    }
    if (strcmp(method, "GET") == 0 && strcmp(path, object_path) == 0) {
      if (read_body(fd, buffer, head_length, have, 0, &body_length) != 0)
        return send_error(fd, 400, "Bad Request", "InvalidRequest",
                          "the GET request is malformed");
      return send_response(fd, 200, "OK", "application/octet-stream",
                           g_stored, g_stored_length);
    }
    if (strcmp(method, "HEAD") == 0)
      return send_response(fd, 400, "Bad Request", "application/xml", NULL, 0);
    return send_error(fd, 400, "Bad Request", "InvalidRequest",
                      "unexpected request");
  }

  if (strcmp(method, "HEAD") == 0)
    return send_response(fd, 404, "Not Found", "application/xml", NULL, 0);
  if (read_body(fd, buffer, head_length, have, 0, &body_length) != 0)
    return send_error(fd, 400, "Bad Request", "InvalidRequest",
                      "the request body is missing or too large");
  return send_response(fd, 200, "OK", "application/octet-stream", NULL, 0);
}

int main(int argc, char **argv) {
  if (argc != 4) {
    fprintf(stderr, "usage: gcs-peer created|missing <log-path> <bucket>\n");
    return 2;
  }
  int created;
  if (strcmp(argv[1], "created") == 0)
    created = 1;
  else if (strcmp(argv[1], "missing") == 0)
    created = 0;
  else {
    fprintf(stderr, "gcs-peer: unknown mode '%s'\n", argv[1]);
    return 2;
  }
  const char *log_path = argv[2];
  const char *bucket = argv[3];

  signal(SIGPIPE, SIG_IGN);

  g_log = fopen(log_path, "a");
  if (g_log == NULL) {
    perror("gcs-peer: fopen");
    return 1;
  }

  int listener = socket(AF_INET, SOCK_STREAM, 0);
  if (listener < 0) {
    perror("gcs-peer: socket");
    return 1;
  }
  int reuse = 1;
  if (setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) != 0) {
    perror("gcs-peer: setsockopt");
    return 1;
  }
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) {
    perror("gcs-peer: bind");
    return 1;
  }
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("gcs-peer: getsockname");
    return 1;
  }
  if (listen(listener, 16) != 0) {
    perror("gcs-peer: listen");
    return 1;
  }
  printf("PORT %u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);

  for (;;) {
    int client = accept(listener, NULL, NULL);
    if (client < 0) {
      if (errno == EINTR)
        continue;
      perror("gcs-peer: accept");
      return 1;
    }
    unsigned char buffer[HEAD_CAP];
    size_t head_length = 0;
    size_t have = 0;
    if (read_head(client, buffer, sizeof buffer, &head_length, &have) == 0)
      serve_request(client, buffer, head_length, have, created, bucket);
    close(client);
  }
}
