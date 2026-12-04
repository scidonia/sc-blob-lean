/*
 * The scripted loopback peer for the Azure facade route contract and example.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, and serves the connections the
 * consumer's transport opens until the control pipe says `FINISH`. It never resolves a name and
 * contacts no public network.
 *
 * Usage: peer <mode> <capture-path> <fixtures-directory>
 *
 * Control pipe (stdin):
 *
 *   FINISH   write the capture, print `DONE`, and exit zero
 *
 * Capture records, one block per served exchange:
 *
 *   REQUEST <n>
 *   METHOD <method>
 *   TARGET <request-target, every `sig` query value redacted as `sig=<redacted>`>
 *   LENGTH <received body bytes>
 *   BODY <lowercase hex of the received body>
 *
 * It records no Authorization, credential, or signature text, and never prints a target.
 *
 * Modes:
 *   put                201 for the PUT the case drives
 *   roundtrip          PUT 201 storing the body; GET of that same target returns the stored bytes
 *   list               200 with fixtures/containers-route-page.xml only for GET `/` with
 *                      `comp=list` and `prefix=contract-`; every other route is a generic 404
 *   sas-error          403 with fixtures/service-sas-error.xml only for GET the named blob
 *   head               200 with the fixed HEAD metadata only for HEAD `/media/hero.png`
 *   delete-blob        202 only for DELETE `/media/hero.png`
 *   upload             the two ordered stage routes and the commit route, each 201; any other
 *                      route or order is a generic 404
 *   create-container   201 only for PUT `/media?restype=container`
 *   delete-container   202 only for DELETE `/media?restype=container`
 *   sas-read-error     403 with one chunk of fixtures/service-sas-read-error.xml and then a
 *                      malformed chunk header, only for GET the named body-read blob
 *   example            the roundtrip PUT/GET flow for the example blob, then the list page only
 *                      for GET `/` with `comp=list` and `prefix=media`
 *
 * A mode that serves a response fixture checks the method, path, and named query first and
 * answers anything else with a generic 404, so a wrong route cannot pass by receiving the
 * fixture. The example's list branch is gated the same way.
 *
 * A cut that refuses the GET before sending it leaves only the PUT in the capture; `FINISH`
 * still completes normally, so the contract reports the missing GET rather than hanging.
 */

#define _POSIX_C_SOURCE 200809L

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
#define BODY_CAP (1024u * 1024u)
#define FIXTURE_CAP (64u * 1024u)
#define LINE_CAP 4096u

static unsigned char g_body[BODY_CAP];
static size_t g_body_length = 0;
static unsigned char g_stored[BODY_CAP];
static size_t g_stored_length = 0;
static int g_stored_valid = 0;
static char g_stored_target[LINE_CAP];
static char g_method[16];
static char g_target[LINE_CAP];
static char g_target_path[LINE_CAP];
static unsigned char g_fixture[FIXTURE_CAP];
static FILE *g_capture = NULL;
static int g_served = 0;
static int g_upload_step = 0;
static char g_line[LINE_CAP];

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

/* Read one line from the control pipe. 1 on a line, 0 on end of file, -1 on error. */
static int read_line(int fd, char *buffer, size_t capacity) {
  size_t used = 0;
  for (;;) {
    char byte = 0;
    ssize_t got = read(fd, &byte, 1);
    if (got < 0) {
      if (errno == EINTR)
        continue;
      return -1;
    }
    if (got == 0)
      return 0;
    if (byte == '\n') {
      buffer[used] = '\0';
      return 1;
    }
    if (used + 1 < capacity)
      buffer[used++] = byte;
  }
}

/* Write the request target with every `sig` query value replaced, so a bearer value cannot
   reach the capture or a log. The parameter name itself is safe. */
static void write_target(FILE *out, const char *target) {
  fprintf(out, "TARGET ");
  const char *at = target;
  while (*at != '\0') {
    if (strncasecmp(at, "sig=", 4) == 0) {
      fputs("sig=<redacted>", out);
      at += 4;
      while (*at != '\0' && *at != '&')
        at++;
    } else {
      fputc(*at, out);
      at++;
    }
  }
  fputc('\n', out);
}

/* Parse the request line and the declared body length, writing the safe capture as it goes.
   The caller supplies a head buffer whose capacity is HEAD_CAP. */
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
  if (strlen(line) + 1 > sizeof g_method)
    return -1;
  memcpy(g_method, line, strlen(line) + 1);
  size_t path_length = strcspn(target, "?");
  if (path_length + 1 > sizeof g_target_path)
    return -1;
  memcpy(g_target_path, target, path_length);
  g_target_path[path_length] = '\0';
  if (strlen(target) + 1 > sizeof g_target)
    return -1;
  memcpy(g_target, target, strlen(target) + 1);
  fprintf(out, "METHOD %s\n", line);
  write_target(out, target);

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
    char *value = colon + 1;
    while (*value == ' ' || *value == '\t')
      value++;
    if (strcasecmp(line, "Content-Length") == 0) {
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

static int write_body_record(FILE *out, const unsigned char *body, size_t received) {
  static const char hex[] = "0123456789abcdef";
  fprintf(out, "LENGTH %zu\n", received);
  fprintf(out, "BODY ");
  for (size_t i = 0; i < received; i++) {
    fputc(hex[body[i] >> 4], out);
    fputc(hex[body[i] & 0x0F], out);
  }
  fputc('\n', out);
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

static int respond(int fd, int code, const char *reason, const char *content_type,
                   const unsigned char *body, size_t body_length) {
  char head[512];
  int written = snprintf(head, sizeof head,
                         "HTTP/1.1 %d %s\r\nContent-Type: %s\r\n"
                         "Content-Length: %zu\r\n\r\n",
                         code, reason, content_type, body_length);
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)written) != 0)
    return -1;
  return send_all(fd, body, body_length);
}

static int load_fixture(const char *fixtures, const char *name, size_t *length) {
  char path[4096];
  int made = snprintf(path, sizeof path, "%s/%s", fixtures, name);
  if (made < 0 || (size_t)made >= sizeof path)
    return -1;
  FILE *file = fopen(path, "rb");
  if (file == NULL)
    return -1;
  size_t got = fread(g_fixture, 1, sizeof g_fixture, file);
  int failed = ferror(file);
  fclose(file);
  if (failed)
    return -1;
  *length = got;
  return 0;
}

static int respond_fixture(int fd, int code, const char *reason,
                           const char *fixtures, const char *name) {
  size_t length = 0;
  if (load_fixture(fixtures, name, &length) != 0)
    return -1;
  return respond(fd, code, reason, "application/xml", g_fixture, length);
}

/* Whether the last parsed request used `name` as its method. */
static int method_is(const char *name) {
  return strcmp(g_method, name) == 0;
}

/* Whether the target's query carries `name=value` as one of its pairs, compared byte for byte.
   The method and path are checked separately by the caller. */
static int query_is(const char *target, const char *name, const char *value) {
  const char *query = strchr(target, '?');
  if (query == NULL)
    return 0;
  query++;
  size_t name_length = strlen(name);
  size_t value_length = strlen(value);
  while (*query != '\0') {
    const char *end = strchr(query, '&');
    if (end == NULL)
      end = query + strlen(query);
    const char *equals = memchr(query, '=', (size_t)(end - query));
    if (equals != NULL && (size_t)(equals - query) == name_length &&
        memcmp(query, name, name_length) == 0 &&
        (size_t)(end - equals - 1) == value_length &&
        memcmp(equals + 1, value, value_length) == 0)
      return 1;
    query = *end == '\0' ? end : end + 1;
  }
  return 0;
}

/* The fixed HEAD metadata the head case reads. A HEAD response carries no body, so the
   declared Content-Length is a metadata field rather than bytes on the wire. */
static int respond_head_metadata(int fd) {
  static const char head[] =
    "HTTP/1.1 200 OK\r\n"
    "ETag: \"head-etag-1\"\r\n"
    "Content-Type: application/octet-stream\r\n"
    "Content-Length: 11\r\n"
    "\r\n";
  return send_all(fd, head, sizeof head - 1);
}

/* A 403 whose body is one complete chunk carrying the fixture, followed by a malformed chunk
   header. Draining the error body therefore ends in a wire refusal; the fixture bytes are never
   logged and the response is only served for the exact body-read route. */
static int respond_chunked_fixture_error(int fd, const char *fixtures, const char *name) {
  size_t length = 0;
  if (load_fixture(fixtures, name, &length) != 0)
    return -1;
  static const char head[] =
    "HTTP/1.1 403 Forbidden\r\n"
    "Content-Type: application/xml\r\n"
    "Transfer-Encoding: chunked\r\n"
    "\r\n";
  if (send_all(fd, head, sizeof head - 1) != 0)
    return -1;
  char size_line[32];
  int made = snprintf(size_line, sizeof size_line, "%zx\r\n", length);
  if (made < 0 || (size_t)made >= sizeof size_line)
    return -1;
  if (send_all(fd, size_line, (size_t)made) != 0)
    return -1;
  if (send_all(fd, g_fixture, length) != 0)
    return -1;
  if (send_all(fd, "\r\n", 2) != 0)
    return -1;
  static const char malformed[] = "not-a-chunk-size\r\n";
  return send_all(fd, malformed, sizeof malformed - 1);
}

/* Keep the exact bytes a PUT sent for the target, so the GET of that same target can return
   them. The capture already holds the safe record; the bytes stay in memory only. */
static void remember_put(size_t length) {
  if (length > sizeof g_stored)
    length = sizeof g_stored;
  memcpy(g_stored, g_body, length);
  g_stored_length = length;
  g_stored_valid = 1;
  snprintf(g_stored_target, sizeof g_stored_target, "%s", g_target_path);
}

static int is_get_of_stored(void) {
  return strcmp(g_method, "GET") == 0 && g_stored_valid &&
         strcmp(g_stored_target, g_target_path) == 0;
}

static int serve_one(int listener, const char *mode, const char *fixtures) {
  int client = accept(listener, NULL, NULL);
  if (client < 0)
    return -1;

  unsigned char buffer[HEAD_CAP];
  size_t head_length = 0;
  size_t have = 0;
  if (read_head(client, buffer, sizeof buffer, &head_length, &have) != 0) {
    close(client);
    return -1;
  }

  fprintf(g_capture, "REQUEST %d\n", g_served + 1);
  long declared = -1;
  if (observe_request(g_capture, buffer, head_length, &declared) != 0) {
    close(client);
    return -1;
  }
  size_t received = 0;
  if (read_body(client, buffer, head_length, have, declared, g_body, &received) != 0) {
    close(client);
    return -1;
  }
  g_body_length = received;
  write_body_record(g_capture, g_body, received);
  fflush(g_capture);

  g_served++;

  int status = 0;
  if (strcmp(mode, "put") == 0) {
    status = respond(client, 201, "Created", "application/octet-stream", NULL, 0);
  } else if (strcmp(mode, "roundtrip") == 0) {
    if (strcmp(g_method, "PUT") == 0) {
      remember_put(received);
      status = respond(client, 201, "Created", "application/octet-stream", NULL, 0);
    } else if (is_get_of_stored()) {
      status = respond(client, 200, "OK", "application/octet-stream",
                       g_stored, g_stored_length);
    } else {
      status = respond(client, 404, "Not Found", "application/octet-stream", NULL, 0);
    }
  } else if (strcmp(mode, "list") == 0) {
    if (method_is("GET") && strcmp(g_target_path, "/") == 0 &&
        query_is(g_target, "comp", "list") && query_is(g_target, "prefix", "contract-"))
      status = respond_fixture(client, 200, "OK", fixtures, "containers-route-page.xml");
    else
      status = respond(client, 404, "Not Found", "text/plain", NULL, 0);
  } else if (strcmp(mode, "sas-error") == 0) {
    if (method_is("GET") && strcmp(g_target_path, "/media/hero.png") == 0)
      status = respond_fixture(client, 403, "Forbidden", fixtures, "service-sas-error.xml");
    else
      status = respond(client, 404, "Not Found", "text/plain", NULL, 0);
  } else if (strcmp(mode, "head") == 0) {
    if (method_is("HEAD") && strcmp(g_target, "/media/hero.png") == 0)
      status = respond_head_metadata(client);
    else
      status = respond(client, 404, "Not Found", "text/plain", NULL, 0);
  } else if (strcmp(mode, "delete-blob") == 0) {
    if (method_is("DELETE") && strcmp(g_target, "/media/hero.png") == 0)
      status = respond(client, 202, "Accepted", "application/octet-stream", NULL, 0);
    else
      status = respond(client, 404, "Not Found", "text/plain", NULL, 0);
  } else if (strcmp(mode, "upload") == 0) {
    if (method_is("PUT") && strcmp(g_target_path, "/archive/report.bin") == 0 &&
        g_upload_step == 0 && query_is(g_target, "comp", "block") &&
        query_is(g_target, "blockid", "YmxvY2stMDAx")) {
      g_upload_step = 1;
      status = respond(client, 201, "Created", "application/octet-stream", NULL, 0);
    } else if (method_is("PUT") && strcmp(g_target_path, "/archive/report.bin") == 0 &&
               g_upload_step == 1 && query_is(g_target, "comp", "block") &&
               query_is(g_target, "blockid", "YmxvY2stMDAy")) {
      g_upload_step = 2;
      status = respond(client, 201, "Created", "application/octet-stream", NULL, 0);
    } else if (method_is("PUT") && strcmp(g_target_path, "/archive/report.bin") == 0 &&
               g_upload_step == 2 && query_is(g_target, "comp", "blocklist")) {
      g_upload_step = 3;
      status = respond(client, 201, "Created", "application/octet-stream", NULL, 0);
    } else {
      status = respond(client, 404, "Not Found", "text/plain", NULL, 0);
    }
  } else if (strcmp(mode, "create-container") == 0) {
    if (method_is("PUT") && strcmp(g_target, "/media?restype=container") == 0)
      status = respond(client, 201, "Created", "application/octet-stream", NULL, 0);
    else
      status = respond(client, 404, "Not Found", "text/plain", NULL, 0);
  } else if (strcmp(mode, "delete-container") == 0) {
    if (method_is("DELETE") && strcmp(g_target, "/media?restype=container") == 0)
      status = respond(client, 202, "Accepted", "application/octet-stream", NULL, 0);
    else
      status = respond(client, 404, "Not Found", "text/plain", NULL, 0);
  } else if (strcmp(mode, "sas-read-error") == 0) {
    if (method_is("GET") && strcmp(g_target_path, "/sas-failure/body-read.bin") == 0)
      status = respond_chunked_fixture_error(client, fixtures, "service-sas-read-error.xml");
    else
      status = respond(client, 404, "Not Found", "text/plain", NULL, 0);
  } else if (strcmp(mode, "example") == 0) {
    if (strcmp(g_method, "PUT") == 0) {
      remember_put(received);
      status = respond(client, 201, "Created", "application/octet-stream", NULL, 0);
    } else if (is_get_of_stored()) {
      status = respond(client, 200, "OK", "application/octet-stream",
                       g_stored, g_stored_length);
    } else if (method_is("GET") && strcmp(g_target_path, "/") == 0 &&
               query_is(g_target, "comp", "list") && query_is(g_target, "prefix", "media")) {
      status = respond_fixture(client, 200, "OK", fixtures, "containers-page.xml");
    } else {
      status = respond(client, 404, "Not Found", "text/plain", NULL, 0);
    }
  } else {
    status = -1;
  }
  close(client);
  return status;
}

static int finish(void) {
  if (g_capture != NULL) {
    fflush(g_capture);
    fclose(g_capture);
    g_capture = NULL;
  }
  printf("DONE\n");
  fflush(stdout);
  return 0;
}

int main(int argc, char **argv) {
  if (argc != 4) {
    fprintf(stderr, "usage: peer <mode> <capture-path> <fixtures-directory>\n");
    return 2;
  }
  const char *mode = argv[1];
  const char *capture_path = argv[2];
  const char *fixtures = argv[3];
  signal(SIGPIPE, SIG_IGN);

  static const char *modes[] = {
    "put", "roundtrip", "list", "sas-error", "head", "delete-blob", "upload",
    "create-container", "delete-container", "sas-read-error", "example"
  };
  int known = 0;
  for (size_t i = 0; i < sizeof modes / sizeof modes[0]; i++) {
    if (strcmp(mode, modes[i]) == 0)
      known = 1;
  }
  if (!known) {
    fprintf(stderr, "peer: unknown mode\n");
    return 2;
  }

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
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("peer: getsockname");
    close(listener);
    return 1;
  }
  if (listen(listener, 8) != 0) {
    perror("peer: listen");
    close(listener);
    return 1;
  }
  printf("PORT %u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);

  g_capture = fopen(capture_path, "w");
  if (g_capture == NULL) {
    fprintf(stderr, "peer: cannot open capture\n");
    close(listener);
    return 1;
  }

  struct pollfd pending[2];
  pending[0].fd = STDIN_FILENO;
  pending[0].events = POLLIN;
  pending[0].revents = 0;
  pending[1].fd = listener;
  pending[1].events = POLLIN;
  pending[1].revents = 0;

  for (;;) {
    int ready = poll(pending, 2, -1);
    if (ready < 0) {
      if (errno == EINTR)
        continue;
      break;
    }
    if (pending[0].revents & (POLLIN | POLLHUP)) {
      int got = read_line(STDIN_FILENO, g_line, sizeof g_line);
      if (got <= 0) {
        finish();
        close(listener);
        return 0;
      }
      if (strcmp(g_line, "FINISH") == 0) {
        finish();
        close(listener);
        return 0;
      }
      continue;
    }
    if (pending[1].revents & POLLIN) {
      /* A refused or malformed exchange is left out of the capture; the contract's assertions
         report the missing record rather than hiding it. */
      serve_one(listener, mode, fixtures);
      continue;
    }
    if (pending[0].revents & (POLLERR | POLLNVAL))
      break;
    if (pending[1].revents & (POLLERR | POLLNVAL))
      break;
  }

  finish();
  close(listener);
  return 1;
}
