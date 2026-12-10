/*
 * The B4-local scripted loopback peer for the S3 object-operation contract.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, serves exactly one connection,
 * and exits. It never resolves a name or contacts the public network.
 *
 * Usage: peer <mode> <capture-path>
 *            [<expected-request-region> <expected-provider-region> <expected-service>]
 *
 * Before answering, it writes a capture of the request it received:
 *
 *   METHOD <method>
 *   TARGET <request-target>
 *   HEADER <lowercased-name> <value>      (only the headers this contract observes)
 *   SIGNED <lowercased-name>              (one per SignedHeaders entry)
 *   SCOPE_MATCHES_REQUEST_REGION <true|false>  (only when scope expectations are given)
 *   SCOPE_MATCHES_PROVIDER_REGION <true|false> (only when scope expectations are given)
 *   SCOPE_MATCHES_SERVICE <true|false>         (only when scope expectations are given)
 *   LENGTH <received body bytes>
 *   BODY <lowercase hex of the received body>
 *
 * The capture never includes Authorization, the signature, the credential scope, the access
 * key, or a session token: only the SignedHeaders *names* are extracted from Authorization,
 * and the credential scope is reduced to three booleans before anything is written. The two
 * region expectations are distinct — the caller's configured request region and the provider's
 * own region for the bucket — so one capture shows both that the wire followed the caller and
 * that it differs from what the provider serves.
 *
 * Modes:
 *   get                     200 chunked, `alpha` then `beta` after the consumer's readiness byte
 *   head                    200 with an ETag and one x-amz-meta field
 *   range                   206 with the four bytes `cdef`
 *   if-match                200, empty body
 *   if-none-match           200, empty body
 *   if-modified-since       200, empty body
 *   if-unmodified-since     200, empty body
 *   put                     200, empty body, after reading the declared request body
 *   put-version-one         200 with ETag "version-one"
 *   put-version-two         200 with ETag "version-two"
 *   put-response-etag       200 with ETag "response-one"
 *   put-gcs-generation      200 with an ETag and x-goog-generation: 42
 *   put-count-412           412 PreconditionFailed, then keeps listening for another request
 *                           until the consumer sends its stop byte
 *   get-etag                200 with an ETag and an empty body
 *   head-etag               200 with an ETag and no body
 *   get-generation          200 with an ETag and x-goog-generation: 42
 *   head-generation         200 with an ETag and x-goog-generation: 42
 *   delete                  204, empty body
 *   delete-objects          200, empty body (a multi-object delete answer)
 *   put-tagging             200, empty body, after reading the declared tag-set body
 *   get-tagging             200 with a fixed `<Tagging>` tag-set document
 *   get-acl                 200 with a fixed `<AccessControlPolicy>` document
 *   get-versions            200 with a fixed `<ListVersionsResult>` version-list document
 *   error-501               501 with a NotImplemented `<Error>` document
 *   error-404               404 with a NoSuchKey `<Error>` document
 *   error-404-no-such-bucket 404 with a NoSuchBucket `<Error>` document
 *   error-403               403 with an AccessDenied `<Error>` document
 *   error-409               409 with a ConditionalRequestConflict `<Error>` document
 *   error-412               412 with a PreconditionFailed `<Error>` document
 *   error-301-permanent-redirect 301 with a PermanentRedirect `<Error>` document
 */

#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <ctype.h>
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

/* The headers this contract observes. Everything else, Authorization included, is not
   captured. `x-amz-meta-*` is included as a namespace. */
static int observed_header(const char *name) {
  static const char *names[] = {
      "host", "range", "if-match", "if-none-match", "if-modified-since",
      "if-unmodified-since", "content-type", "content-length", "content-md5",
      "x-amz-content-sha256", "x-goog-if-generation-match"};
  for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
    if (strcasecmp(name, names[i]) == 0)
      return 1;
  }
  return strncasecmp(name, "x-amz-meta-", 11) == 0;
}

/* Emit only the SignedHeaders names carried by an Authorization value. The credential,
   signature, and scope are deliberately never written. */
static void emit_signed_headers(FILE *out, const char *authorization) {
  const char *at = strstr(authorization, "SignedHeaders=");
  if (at == NULL)
    return;
  at += strlen("SignedHeaders=");
  const char *end = strchr(at, ',');
  size_t length = end == NULL ? strlen(at) : (size_t)(end - at);
  char names[2048];
  if (length >= sizeof names)
    length = sizeof names - 1;
  memcpy(names, at, length);
  names[length] = '\0';
  char *save = NULL;
  for (char *token = strtok_r(names, ";", &save); token != NULL;
       token = strtok_r(NULL, ";", &save)) {
    char *name = trim(token);
    if (*name == '\0')
      continue;
    lowercase(name);
    fprintf(out, "SIGNED %s\n", name);
  }
}

/* Compare the credential scope's region with the caller's configured request region and with
   the provider's own region, and its service with the expected service, emitting only three
   booleans. The access key, the scope text, the signature, and the Authorization value itself
   are never written. */
static void emit_scope_matches(FILE *out, const char *authorization,
                               const char *expected_request_region,
                               const char *expected_provider_region,
                               const char *expected_service) {
  if (expected_request_region == NULL || expected_provider_region == NULL ||
      expected_service == NULL)
    return;
  int request_region_matches = 0;
  int provider_region_matches = 0;
  int service_matches = 0;
  const char *at = strstr(authorization, "Credential=");
  if (at != NULL) {
    at += strlen("Credential=");
    size_t length = 0;
    while (at[length] != '\0' && at[length] != ',' && at[length] != ' ' &&
           length + 1 < 512)
      length++;
    char scope[512];
    memcpy(scope, at, length);
    scope[length] = '\0';
    char *fields[5];
    size_t count = 0;
    char *save = NULL;
    for (char *token = strtok_r(scope, "/", &save);
         token != NULL && count < sizeof fields / sizeof fields[0];
         token = strtok_r(NULL, "/", &save))
      fields[count++] = token;
    if (count == sizeof fields / sizeof fields[0]) {
      request_region_matches = strcmp(fields[2], expected_request_region) == 0;
      provider_region_matches = strcmp(fields[2], expected_provider_region) == 0;
      service_matches = strcmp(fields[3], expected_service) == 0;
    }
  }
  fprintf(out, "SCOPE_MATCHES_REQUEST_REGION %s\n",
          request_region_matches ? "true" : "false");
  fprintf(out, "SCOPE_MATCHES_PROVIDER_REGION %s\n",
          provider_region_matches ? "true" : "false");
  fprintf(out, "SCOPE_MATCHES_SERVICE %s\n", service_matches ? "true" : "false");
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

/* Parse the request line and fields, writing the safe capture as it goes. Returns 0 on a
   complete head. `declared` receives Content-Length, or -1 when absent. */
static int observe_request(FILE *out, const unsigned char *buffer,
                           size_t head_length, long *declared,
                           const char *expected_request_region,
                           const char *expected_provider_region,
                           const char *expected_service) {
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
    if (strcasecmp(name, "Authorization") == 0) {
      emit_signed_headers(out, value);
      emit_scope_matches(out, value, expected_request_region,
                         expected_provider_region, expected_service);
    } else if (observed_header(name)) {
      lowercase(name);
      fprintf(out, "HEADER %s %s\n", name, value);
      if (strcmp(name, "content-length") == 0) {
        errno = 0;
        char *stop = NULL;
        long length = strtol(value, &stop, 10);
        if (errno == 0 && stop != value && length >= 0)
          *declared = length;
      }
    }
    line = next + 2;
  }
  return 0;
}

static int write_capture(FILE *out, const unsigned char *body, size_t received,
                         unsigned long requests) {
  static const char hex[] = "0123456789abcdef";
  fprintf(out, "LENGTH %zu\n", received);
  fprintf(out, "BODY ");
  for (size_t i = 0; i < received; i++) {
    fputc(hex[body[i] >> 4], out);
    fputc(hex[body[i] & 0x0F], out);
  }
  fputc('\n', out);
  fprintf(out, "REQUESTS %lu\n", requests);
  return fclose(out) == 0 ? 0 : -1;
}

static int respond(int fd, const char *head) {
  return send_all(fd, head, strlen(head));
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

int main(int argc, char **argv) {
  if (argc != 3 && argc != 6) {
    fprintf(stderr,
            "usage: peer <mode> <capture-path> "
            "[<expected-request-region> <expected-provider-region> <expected-service>]\n");
    return 2;
  }
  const char *mode = argv[1];
  const char *capture_path = argv[2];
  const char *expected_request_region = argc == 6 ? argv[3] : NULL;
  const char *expected_provider_region = argc == 6 ? argv[4] : NULL;
  const char *expected_service = argc == 6 ? argv[5] : NULL;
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
  if (listen(listener, 1) != 0) {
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
  printf("PORT %d\n", (int)ntohs(address.sin_port));
  fflush(stdout);

  int count_mode = strcmp(mode, "put-count-412") == 0;
  unsigned long requests = 0;
  int status = 0;
  for (;;) {
    if (requests > 0) {
      /* Stay listening after a response so a synchronous retry is observed rather than
         refused; the pipe byte the consumer sends after the public call returns stops it. */
      struct pollfd fds[2];
      fds[0].fd = listener;
      fds[0].events = POLLIN;
      fds[0].revents = 0;
      fds[1].fd = STDIN_FILENO;
      fds[1].events = POLLIN;
      fds[1].revents = 0;
      int ready;
      do {
        ready = poll(fds, 2, -1);
      } while (ready < 0 && errno == EINTR);
      if (ready < 0) {
        perror("peer: poll");
        status = 1;
        break;
      }
      if ((fds[0].revents & POLLIN) == 0) {
        if (fds[1].revents & (POLLIN | POLLHUP | POLLERR))
          break;
        continue;
      }
    }

    int client = accept(listener, NULL, NULL);
    if (client < 0) {
      perror("peer: accept");
      status = 1;
      break;
    }
    if (!count_mode)
      close(listener);

  unsigned char buffer[HEAD_CAP];
  size_t head_length = 0;
  size_t have = 0;
  if (read_head(client, buffer, sizeof buffer, &head_length, &have) != 0) {
    fprintf(stderr, "peer: no complete request head\n");
    close(client);
    return 1;
  }

  FILE *out = fopen(capture_path, "w");
  if (out == NULL) {
    fprintf(stderr, "peer: cannot open capture %s\n", capture_path);
    close(client);
    return 1;
  }
  long declared = -1;
  if (observe_request(out, buffer, head_length, &declared,
                      expected_request_region, expected_provider_region,
                      expected_service) != 0) {
    fprintf(stderr, "peer: malformed request head\n");
    fclose(out);
    close(client);
    return 1;
  }
  unsigned char body[BODY_CAP];
  size_t received = 0;
  if (read_body(client, buffer, head_length, have, declared, body, &received) != 0) {
    fprintf(stderr, "peer: request body ended before its declaration\n");
    fclose(out);
    close(client);
    return 1;
  }
  requests += 1;
  if (write_capture(out, body, received, requests) != 0) {
    close(client);
    return 1;
  }

  if (strcmp(mode, "get") == 0) {
    static const char first[] =
        "HTTP/1.1 200 OK\r\n"
        "Content-Type: text/plain\r\n"
        "Transfer-Encoding: chunked\r\n"
        "\r\n"
        "5\r\nalpha\r\n";
    static const char second[] =
        "4\r\nbeta\r\n"
        "0\r\n\r\n";
    status = respond(client, first);
    if (status == 0) {
      /* The consumer signals that it has observed the first data piece before the second
         chunk is sent. One pipe byte orders the two pieces; no delay is involved. */
      unsigned char signal = 0;
      while (read(STDIN_FILENO, &signal, 1) < 0 && errno == EINTR)
        ;
      status = send_all(client, second, sizeof second - 1);
    }
  } else if (strcmp(mode, "head") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\n"
                     "ETag: \"abc123\"\r\n"
                     "x-amz-meta-color: blue\r\n"
                     "Content-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "range") == 0) {
    status = respond(client,
                     "HTTP/1.1 206 Partial Content\r\n"
                     "Content-Type: application/octet-stream\r\n"
                     "Content-Length: 4\r\n\r\n"
                     "cdef");
  } else if (strcmp(mode, "if-match") == 0 ||
             strcmp(mode, "if-none-match") == 0 ||
             strcmp(mode, "if-modified-since") == 0 ||
             strcmp(mode, "if-unmodified-since") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "put") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "put-version-one") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nETag: \"version-one\"\r\n"
                     "Content-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "put-version-two") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nETag: \"version-two\"\r\n"
                     "Content-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "put-response-etag") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nETag: \"response-one\"\r\n"
                     "Content-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "put-gcs-generation") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nETag: \"gcs-etag\"\r\n"
                     "x-goog-generation: 42\r\nContent-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "get-etag") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nETag: \"get-version\"\r\n"
                     "Content-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "head-etag") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nETag: \"head-version\"\r\n"
                     "Content-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "get-generation") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nETag: \"get-etag-control\"\r\n"
                     "x-goog-generation: 42\r\nContent-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "head-generation") == 0) {
    status = respond(client,
                     "HTTP/1.1 200 OK\r\nETag: \"head-etag-control\"\r\n"
                     "x-goog-generation: 42\r\nContent-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "put-count-412") == 0) {
    status = respond_error(client, 412, "Precondition Failed",
                           "PreconditionFailed",
                           "At least one of the pre-conditions you specified did not hold.");
  } else if (strcmp(mode, "error-409") == 0) {
    status = respond_error(client, 409, "Conflict",
                           "ConditionalRequestConflict",
                           "The conditional request conflicted with another request.");
  } else if (strcmp(mode, "delete") == 0) {
    status = respond(client, "HTTP/1.1 204 No Content\r\n\r\n");
  } else if (strcmp(mode, "delete-objects") == 0) {
    status = respond(client, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "put-tagging") == 0) {
    status = respond(client, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
  } else if (strcmp(mode, "get-tagging") == 0) {
    static const char tagging[] =
        "<Tagging><TagSet><Tag><Key>color</Key><Value>blue</Value></Tag></TagSet></Tagging>";
    char head[256];
    int head_length = snprintf(head, sizeof head,
        "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\n"
        "Content-Length: %zu\r\n\r\n",
        sizeof tagging - 1);
    if (head_length < 0 || (size_t)head_length >= sizeof head)
      status = -1;
    else if ((status = send_all(client, head, (size_t)head_length)) == 0)
      status = send_all(client, tagging, sizeof tagging - 1);
  } else if (strcmp(mode, "get-acl") == 0) {
    static const char acl[] =
        "<AccessControlPolicy><Owner><ID>owner-id</ID></Owner>"
        "<AccessControlList><Grant><Grantee><ID>grantee-id</ID></Grantee>"
        "<Permission>READ</Permission></Grant></AccessControlList>"
        "</AccessControlPolicy>";
    char head[256];
    int head_length = snprintf(head, sizeof head,
        "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\n"
        "Content-Length: %zu\r\n\r\n",
        sizeof acl - 1);
    if (head_length < 0 || (size_t)head_length >= sizeof head)
      status = -1;
    else if ((status = send_all(client, head, (size_t)head_length)) == 0)
      status = send_all(client, acl, sizeof acl - 1);
  } else if (strcmp(mode, "get-versions") == 0) {
    static const char versions[] =
        "<ListVersionsResult><Version><Key>versioned.txt</Key>"
        "<VersionId>opaque-version-b</VersionId><IsLatest>true</IsLatest></Version>"
        "<Version><Key>versioned.txt</Key><VersionId>opaque-version-a</VersionId>"
        "<IsLatest>false</IsLatest></Version></ListVersionsResult>";
    char head[256];
    int head_length = snprintf(head, sizeof head,
        "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\n"
        "Content-Length: %zu\r\n\r\n",
        sizeof versions - 1);
    if (head_length < 0 || (size_t)head_length >= sizeof head)
      status = -1;
    else if ((status = send_all(client, head, (size_t)head_length)) == 0)
      status = send_all(client, versions, sizeof versions - 1);
  } else if (strcmp(mode, "error-301-permanent-redirect") == 0) {
    status = respond_error(client, 301, "Moved Permanently", "PermanentRedirect",
                           "The bucket is not served from this region; use its region endpoint.");
  } else if (strcmp(mode, "error-501") == 0) {
    status = respond_error(client, 501, "Not Implemented", "NotImplemented",
                           "The requested operation is not implemented.");
  } else if (strcmp(mode, "error-404") == 0) {
    status = respond_error(client, 404, "Not Found", "NoSuchKey",
                           "The specified key does not exist.");
  } else if (strcmp(mode, "error-404-no-such-bucket") == 0) {
    status = respond_error(client, 404, "Not Found", "NoSuchBucket",
                           "The specified bucket does not exist.");
  } else if (strcmp(mode, "error-403") == 0) {
    status = respond_error(client, 403, "Forbidden", "AccessDenied",
                           "Access Denied.");
  } else if (strcmp(mode, "error-412") == 0) {
    status = respond_error(client, 412, "Precondition Failed",
                           "PreconditionFailed",
                           "At least one of the pre-conditions you specified did not hold.");
  } else {
    fprintf(stderr, "peer: unknown mode %s\n", mode);
    status = 2;
  }

  close(client);
  if (!count_mode)
    break;
  }
  if (count_mode)
    close(listener);
  return status == 0 ? 0 : 1;
}
