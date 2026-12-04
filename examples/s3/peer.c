/*
 * The scripted loopback peer for the S3 facade example.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, serves exactly three sequential
 * connections, and exits. It never resolves a name or reaches the public network.
 *
 * The three requests are the example's round trip:
 *   1. PUT  /bucket/example.txt   store the request body verbatim
 *   2. GET  /bucket/example.txt   serve those stored bytes back
 *   3. GET  /bucket?list-type=2   serve a listing whose one Contents entry names example.txt
 *                                 and reports the stored body's size
 *
 * Any other method, path, or listing marker is answered with a 400 S3 <Error> document, so the
 * example reports the rejected binding rather than a generic transport failure. The peer never
 * reads or writes an Authorization field, a credential, or a presigned query.
 *
 * Usage: peer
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
#define LIST_CAP (BODY_CAP + 1024u)

static const char object_path[] = "/bucket/example.txt";
static const char object_key[] = "example.txt";
static const char bucket_path[] = "/bucket";

static unsigned char stored[BODY_CAP];
static size_t stored_length = 0;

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
                         const char *content_type, const char *etag,
                         const unsigned char *body, size_t body_length) {
  char head[512];
  int written;
  if (etag == NULL)
    written = snprintf(head, sizeof head,
                       "HTTP/1.1 %d %s\r\nContent-Type: %s\r\n"
                       "Content-Length: %zu\r\n\r\n",
                       status, reason, content_type, body_length);
  else
    written = snprintf(head, sizeof head,
                       "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nETag: %s\r\n"
                       "Content-Length: %zu\r\n\r\n",
                       status, reason, content_type, etag, body_length);
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)written) != 0)
    return -1;
  return send_all(fd, body, body_length);
}

static int send_rejection(int fd, const char *message) {
  char body[512];
  int written = snprintf(body, sizeof body,
                         "<Error><Code>InvalidRequest</Code>"
                         "<Message>%s</Message></Error>",
                         message);
  if (written < 0 || (size_t)written >= sizeof body)
    return -1;
  return send_response(fd, 400, "Bad Request", "application/xml", NULL,
                       (const unsigned char *)body, (size_t)written);
}

static int read_body(int fd, const unsigned char *buffer, size_t head_length,
                     size_t have, unsigned char *body, size_t capacity,
                     size_t *body_length) {
  long declared = declared_length(buffer, head_length);
  if (declared < 0 || (size_t)declared > capacity)
    return -1;
  size_t received = 0;
  size_t available = have - head_length;
  if (available > (size_t)declared)
    available = (size_t)declared;
  memcpy(body, buffer + head_length, available);
  received = available;
  while (received < (size_t)declared) {
    ssize_t got = recv(fd, body + received, (size_t)declared - received, 0);
    if (got <= 0)
      return -1;
    received += (size_t)got;
  }
  *body_length = received;
  return 0;
}

static int serve_put(int fd, const unsigned char *buffer, size_t head_length,
                     size_t have) {
  char method[16];
  char target[2048];
  if (request_line(buffer, head_length, method, sizeof method, target,
                   sizeof target) != 0)
    return send_rejection(fd, "the request line is malformed");
  if (strcmp(method, "PUT") != 0 || strcmp(target, object_path) != 0)
    return send_rejection(fd, "expected PUT /bucket/example.txt");
  if (read_body(fd, buffer, head_length, have, stored, sizeof stored,
                &stored_length) != 0)
    return send_rejection(fd, "the PUT body is missing or too large");
  return send_response(fd, 200, "OK", "text/plain", "\"facade-etag\"", NULL, 0);
}

static int serve_get(int fd, const unsigned char *buffer, size_t head_length) {
  char method[16];
  char target[2048];
  if (request_line(buffer, head_length, method, sizeof method, target,
                   sizeof target) != 0)
    return send_rejection(fd, "the request line is malformed");
  if (strcmp(method, "GET") != 0 || strcmp(target, object_path) != 0)
    return send_rejection(fd, "expected GET /bucket/example.txt");
  return send_response(fd, 200, "OK", "text/plain", "\"facade-etag\"", stored,
                       stored_length);
}

static int serve_list(int fd, const unsigned char *buffer, size_t head_length) {
  char method[16];
  char target[2048];
  if (request_line(buffer, head_length, method, sizeof method, target,
                   sizeof target) != 0)
    return send_rejection(fd, "the request line is malformed");
  if (strcmp(method, "GET") != 0)
    return send_rejection(fd, "expected a GET listing");
  char *query = strchr(target, '?');
  size_t path_length = query == NULL ? strlen(target) : (size_t)(query - target);
  if (path_length != strlen(bucket_path) ||
      memcmp(target, bucket_path, path_length) != 0 || query == NULL ||
      strstr(query, "list-type=2") == NULL)
    return send_rejection(fd, "expected GET /bucket?list-type=2");
  char body[LIST_CAP];
  int written = snprintf(body, sizeof body,
                         "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
                         "<ListBucketResult>"
                         "<Name>bucket</Name><Prefix></Prefix>"
                         "<KeyCount>1</KeyCount><MaxKeys>1000</MaxKeys>"
                         "<IsTruncated>false</IsTruncated>"
                         "<Contents>"
                         "<Key>%s</Key>"
                         "<LastModified>2026-12-03T00:00:00.000Z</LastModified>"
                         "<ETag>\"facade-etag\"</ETag>"
                         "<Size>%zu</Size>"
                         "</Contents>"
                         "</ListBucketResult>",
                         object_key, stored_length);
  if (written < 0 || (size_t)written >= sizeof body)
    return -1;
  return send_response(fd, 200, "OK", "application/xml", NULL,
                       (const unsigned char *)body, (size_t)written);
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

  int status = 0;
  for (int index = 0; index < 3 && status == 0; index++) {
    int client = accept(listener, NULL, NULL);
    if (client < 0) {
      perror("peer: accept");
      status = 1;
      break;
    }
    unsigned char buffer[HEAD_CAP];
    size_t head_length = 0;
    size_t have = 0;
    if (read_head(client, buffer, sizeof buffer, &head_length, &have) != 0) {
      fprintf(stderr, "peer: no complete request head\n");
      close(client);
      status = 1;
      break;
    }
    if (index == 0)
      status = serve_put(client, buffer, head_length, have);
    else if (index == 1)
      status = serve_get(client, buffer, head_length);
    else
      status = serve_list(client, buffer, head_length);
    close(client);
    if (status != 0)
      break;
  }

  close(listener);
  return status == 0 ? 0 : 1;
}
