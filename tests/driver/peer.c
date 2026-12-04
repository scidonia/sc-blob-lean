/*
 * The scripted loopback peer for the Blob.Driver contract.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, serves a finite number of
 * sequential connections, and exits. It never resolves a name or contacts the public network.
 *
 * Usage: peer <mode> <capture-prefix> [extra]
 *
 * Each request is written to `<capture-prefix>.<index>` as:
 *
 *   METHOD <method>
 *   TARGET <request-target>
 *   FIELD <lowercased-name>       (only for the six credential/signing field names)
 *
 * Field values are never written: the presence of the name is all the contract observes.
 *
 * Modes:
 *   retry-safety         503 ServiceUnavailable for three requests
 *   retry-503-200        503 ServiceUnavailable, then 200
 *   non-retryable-400    400 InvalidRequest
 *   redirect-matrix      one response with the status in argv[3], Location /moved
 *   redirect-301-region  301 Location /moved and x-amz-bucket-region: eu-west-1
 *   region-400           400 and x-amz-bucket-region: eu-west-1
 *   redirect-loop        three 307 responses pointing at /loop1, /loop2, /loop3
 *   redirect-retry-200   302 Location /moved, 503 ServiceUnavailable, 200
 *   cross-origin-origin  302 pointing at 127.0.0.1:argv[3]/target
 *   cross-origin-target  200
 */

#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <ctype.h>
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

static void lowercase(char *text) {
  for (; *text != '\0'; text++)
    *text = (char)tolower((unsigned char)*text);
}

static char *trim(char *text) {
  while (*text == ' ' || *text == '\t')
    text++;
  char *end = text + strlen(text);
  while (end > text && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r'))
    *--end = '\0';
  return text;
}

/* The six fields the cross-origin case observes, by name only. */
static int credential_field(const char *name) {
  static const char *names[] = {
      "authorization", "cookie", "proxy-authorization",
      "x-amz-security-token", "x-amz-date", "x-amz-content-sha256"};
  for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
    if (strcasecmp(name, names[i]) == 0)
      return 1;
  }
  return 0;
}

static int read_body(int fd, const unsigned char *buffer, size_t head_length,
                     size_t have, long declared, unsigned char *body,
                     size_t *received) {
  if (declared < 0)
    declared = 0;
  if ((size_t)declared > BODY_CAP)
    return -1;
  size_t available = have > head_length ? have - head_length : 0;
  if (available > (size_t)declared)
    available = (size_t)declared;
  if (available > 0)
    memcpy(body, buffer + head_length, available);
  size_t got = available;
  while (got < (size_t)declared) {
    ssize_t more = recv(fd, body + got, (size_t)declared - got, 0);
    if (more <= 0)
      return -1;
    got += (size_t)more;
  }
  *received = got;
  return 0;
}

/* Parse the request line and fields, writing only method, target, and credential-field
   presence. Returns 0 on a complete head. `declared` receives Content-Length, or -1. */
static int observe_request(FILE *out, const unsigned char *buffer,
                           size_t head_length, long *declared) {
  char head[HEAD_CAP + 1];
  if (head_length > HEAD_CAP)
    return -1;
  memcpy(head, buffer, head_length);
  head[head_length] = '\0';

  char *line = head;
  char *end = strstr(line, "\r\n");
  if (end == NULL)
    return -1;
  *end = '\0';

  char *first_space = strchr(line, ' ');
  if (first_space == NULL)
    return -1;
  *first_space = '\0';
  char *target = first_space + 1;
  char *second_space = strchr(target, ' ');
  if (second_space != NULL)
    *second_space = '\0';
  fprintf(out, "METHOD %s\n", line);
  fprintf(out, "TARGET %s\n", target);

  *declared = -1;
  line = end + 2;
  while (*line != '\0') {
    char *next = strstr(line, "\r\n");
    if (next == NULL)
      return -1;
    *next = '\0';
    if (*line == '\0')
      break;
    char *colon = strchr(line, ':');
    if (colon == NULL)
      return -1;
    *colon = '\0';
    char *name = trim(line);
    char *value = trim(colon + 1);
    if (credential_field(name)) {
      lowercase(name);
      fprintf(out, "FIELD %s\n", name);
    }
    if (strcasecmp(name, "content-length") == 0) {
      errno = 0;
      char *stop = NULL;
      long length = strtol(value, &stop, 10);
      if (errno == 0 && stop != value && length >= 0)
        *declared = length;
    }
    line = next + 2;
  }
  return 0;
}

static int respond(int fd, const char *head) {
  return send_all(fd, head, strlen(head));
}

static int respond_empty(int fd, int status, const char *reason,
                         const char *location, const char *region) {
  char head[1024];
  int length = snprintf(head, sizeof head, "HTTP/1.1 %d %s\r\n", status, reason);
  if (length < 0 || (size_t)length >= sizeof head)
    return -1;
  if (location != NULL) {
    int more = snprintf(head + length, sizeof head - (size_t)length,
                        "Location: %s\r\n", location);
    if (more < 0 || (size_t)(length + more) >= sizeof head)
      return -1;
    length += more;
  }
  if (region != NULL) {
    int more = snprintf(head + length, sizeof head - (size_t)length,
                        "x-amz-bucket-region: %s\r\n", region);
    if (more < 0 || (size_t)(length + more) >= sizeof head)
      return -1;
    length += more;
  }
  int more = snprintf(head + length, sizeof head - (size_t)length,
                      "Content-Length: 0\r\n\r\n");
  if (more < 0 || (size_t)(length + more) >= sizeof head)
    return -1;
  length += more;
  return respond(fd, head);
}

static int respond_error(int fd, int status, const char *reason,
                         const char *code, const char *message) {
  char body[1024];
  int body_length = snprintf(body, sizeof body,
                             "<Error><Code>%s</Code><Message>%s</Message></Error>",
                             code, message);
  if (body_length < 0 || (size_t)body_length >= sizeof body)
    return -1;
  char head[512];
  int head_length = snprintf(
      head, sizeof head,
      "HTTP/1.1 %d %s\r\nContent-Type: application/xml\r\nContent-Length: %d\r\n\r\n",
      status, reason, body_length);
  if (head_length < 0 || (size_t)head_length >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)head_length) != 0)
    return -1;
  return send_all(fd, body, (size_t)body_length);
}

static int serve_count(const char *mode) {
  if (strcmp(mode, "retry-safety") == 0)
    return 3;
  if (strcmp(mode, "retry-503-200") == 0)
    return 2;
  if (strcmp(mode, "redirect-loop") == 0)
    return 3;
  if (strcmp(mode, "redirect-retry-200") == 0)
    return 3;
  return 1;
}

int main(int argc, char **argv) {
  if (argc < 3) {
    fprintf(stderr, "usage: peer <mode> <capture-prefix> [extra]\n");
    return 2;
  }
  const char *mode = argv[1];
  const char *capture_prefix = argv[2];
  int extra = argc >= 4 ? atoi(argv[3]) : 0;
  signal(SIGPIPE, SIG_IGN);

  int listener = socket(AF_INET, SOCK_STREAM, 0);
  if (listener < 0) {
    perror("peer: socket");
    return 1;
  }
  int reuse = 1;
  if (setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) != 0) {
    perror("peer: setsockopt");
    close(listener);
    return 1;
  }
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) {
    perror("peer: bind");
    close(listener);
    return 1;
  }
  if (listen(listener, 8) != 0) {
    perror("peer: listen");
    close(listener);
    return 1;
  }
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("peer: getsockname");
    close(listener);
    return 1;
  }
  int port = (int)ntohs(address.sin_port);
  printf("PORT %d\n", port);
  fflush(stdout);

  int count = serve_count(mode);
  char base[256];
  snprintf(base, sizeof base, "http://127.0.0.1:%d", port);

  for (int index = 0; index < count; index++) {
    int client = accept(listener, NULL, NULL);
    if (client < 0) {
      if (errno == EINTR)
        continue;
      perror("peer: accept");
      close(listener);
      return 1;
    }

    unsigned char buffer[HEAD_CAP];
    size_t head_length = 0;
    size_t have = 0;
    if (read_head(client, buffer, sizeof buffer, &head_length, &have) != 0) {
      fprintf(stderr, "peer: no complete request head\n");
      close(client);
      close(listener);
      return 1;
    }

    char capture_path[512];
    snprintf(capture_path, sizeof capture_path, "%s.%d", capture_prefix, index);
    FILE *out = fopen(capture_path, "w");
    if (out == NULL) {
      fprintf(stderr, "peer: cannot open capture %s\n", capture_path);
      close(client);
      close(listener);
      return 1;
    }
    long declared = -1;
    if (observe_request(out, buffer, head_length, &declared) != 0) {
      fprintf(stderr, "peer: malformed request head\n");
      fclose(out);
      close(client);
      close(listener);
      return 1;
    }
    fclose(out);
    unsigned char body[BODY_CAP];
    size_t received = 0;
    if (read_body(client, buffer, head_length, have, declared, body, &received) != 0) {
      fprintf(stderr, "peer: request body ended before its declaration\n");
      close(client);
      close(listener);
      return 1;
    }

    int status = 0;
    char location[512];
    if (strcmp(mode, "retry-safety") == 0) {
      status = respond_error(client, 503, "Service Unavailable",
                             "ServiceUnavailable", "Please retry.");
    } else if (strcmp(mode, "retry-503-200") == 0) {
      if (index == 0)
        status = respond_error(client, 503, "Service Unavailable",
                               "ServiceUnavailable", "Please retry.");
      else
        status = respond_empty(client, 200, "OK", NULL, NULL);
    } else if (strcmp(mode, "non-retryable-400") == 0) {
      status = respond_error(client, 400, "Bad Request", "InvalidRequest",
                             "The request is invalid.");
    } else if (strcmp(mode, "redirect-matrix") == 0) {
      snprintf(location, sizeof location, "%s/moved", base);
      status = respond_empty(client, extra, "Redirect", location, NULL);
    } else if (strcmp(mode, "redirect-301-region") == 0) {
      snprintf(location, sizeof location, "%s/moved", base);
      status = respond_empty(client, 301, "Moved Permanently", location, "eu-west-1");
    } else if (strcmp(mode, "region-400") == 0) {
      status = respond_empty(client, 400, "Bad Request", NULL, "eu-west-1");
    } else if (strcmp(mode, "redirect-loop") == 0) {
      snprintf(location, sizeof location, "%s/loop%d", base, index + 1);
      status = respond_empty(client, 307, "Temporary Redirect", location, NULL);
    } else if (strcmp(mode, "redirect-retry-200") == 0) {
      if (index == 0) {
        snprintf(location, sizeof location, "%s/moved", base);
        status = respond_empty(client, 302, "Found", location, NULL);
      } else if (index == 1) {
        status = respond_error(client, 503, "Service Unavailable",
                               "ServiceUnavailable", "Please retry.");
      } else {
        status = respond_empty(client, 200, "OK", NULL, NULL);
      }
    } else if (strcmp(mode, "cross-origin-origin") == 0) {
      snprintf(location, sizeof location, "http://127.0.0.1:%d/target", extra);
      status = respond_empty(client, 302, "Found", location, NULL);
    } else if (strcmp(mode, "cross-origin-target") == 0) {
      status = respond_empty(client, 200, "OK", NULL, NULL);
    } else {
      fprintf(stderr, "peer: unknown mode %s\n", mode);
      status = -1;
    }

    close(client);
    if (status != 0) {
      close(listener);
      return 1;
    }
  }

  close(listener);
  return 0;
}
