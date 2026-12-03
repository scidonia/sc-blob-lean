/*
 * The scripted loopback peer for the S3 listing checks.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, and never resolves a name or
 * reaches the public network.
 *
 * Modes:
 *   direct     answer one direct listObjectsV2 call. The method, path, and parsed query fields
 *              are checked against the configured listing options: list-type, prefix, delimiter,
 *              start-after, and max-keys, with no continuation token. The fixed first page is
 *              served. A mismatch is answered with a 400 S3 <Error> document whose Message
 *              names the request and field, so the consumer's assertion reports the rejected
 *              binding rather than a generic transport failure.
 *   cursor     serve three ListObjectsV2 pages in order. Each request's method, path, and
 *              parsed query fields are checked against the scripted page it asks for: the
 *              listing fields, the start-after position on the first request only, and the
 *              continuation token the previous page returned. A mismatch is answered with a
 *              400 S3 <Error> document whose Message names the request and field, so the
 *              consumer's assertion reports the rejected binding rather than a generic
 *              transport failure.
 *   malformed  answer one request with a well-formed HTTP 200 whose listing body has a
 *              mismatched closing tag
 *   truncated  answer one request with a well-formed HTTP 200 whose listing body ends after an
 *              opening Contents element
 *
 * Usage: peer direct|cursor|malformed|truncated
 */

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
#define PAIRS_CAP 32
#define NAME_CAP 128
#define VALUE_CAP 512

struct Pair {
  char name[NAME_CAP];
  char value[VALUE_CAP];
};

static const char page_one[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
    "<ListBucketResult>"
    "<Name>bucket</Name><Prefix>photos/</Prefix>"
    "<KeyCount>1</KeyCount><MaxKeys>2</MaxKeys>"
    "<IsTruncated>true</IsTruncated>"
    "<NextContinuationToken>token-A</NextContinuationToken>"
    "<Contents>"
    "<Key>photos/2024/a.jpg</Key>"
    "<LastModified>2026-12-01T10:00:00.000Z</LastModified>"
    "<ETag>\"etag-a\"</ETag>"
    "<Size>11</Size>"
    "</Contents>"
    "<CommonPrefixes><Prefix>photos/2025/</Prefix></CommonPrefixes>"
    "</ListBucketResult>";

static const char page_two[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
    "<ListBucketResult>"
    "<Name>bucket</Name><Prefix>photos/</Prefix>"
    "<KeyCount>0</KeyCount><MaxKeys>2</MaxKeys>"
    "<IsTruncated>true</IsTruncated>"
    "<NextContinuationToken>token-B</NextContinuationToken>"
    "</ListBucketResult>";

static const char page_three[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
    "<ListBucketResult>"
    "<Name>bucket</Name><Prefix>photos/</Prefix>"
    "<KeyCount>1</KeyCount><MaxKeys>2</MaxKeys>"
    "<IsTruncated>false</IsTruncated>"
    "<Contents>"
    "<Key>photos/2025/b.jpg</Key>"
    "<LastModified>2026-12-01T11:00:00.000Z</LastModified>"
    "<ETag>\"etag-b\"</ETag>"
    "<Size>22</Size>"
    "</Contents>"
    "</ListBucketResult>";

static const char malformed_body[] =
    "<ListBucketResult><Contents></Wrong></ListBucketResult>";

static const char truncated_body[] =
    "<ListBucketResult><Contents>";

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

static int percent_decode(const char *source, char *out, size_t capacity) {
  size_t written = 0;
  for (size_t i = 0; source[i] != '\0'; i++) {
    unsigned char byte = (unsigned char)source[i];
    if (byte == '%') {
      if (!isxdigit((unsigned char)source[i + 1]) ||
          !isxdigit((unsigned char)source[i + 2]))
        return -1;
      char hex[3] = {source[i + 1], source[i + 2], '\0'};
      byte = (unsigned char)strtoul(hex, NULL, 16);
      i += 2;
    }
    if (written + 1 >= capacity)
      return -1;
    out[written++] = (char)byte;
  }
  out[written] = '\0';
  return 0;
}

static int copy_text(char *destination, size_t capacity, const char *source,
                     size_t length) {
  if (length + 1 > capacity)
    return -1;
  memcpy(destination, source, length);
  destination[length] = '\0';
  return 0;
}

/* Split the request-target's query into decoded name/value pairs. */
static int parse_query(const char *target, struct Pair *pairs, int *count) {
  const char *query = strchr(target, '?');
  int used = 0;
  if (query != NULL) {
    query++;
    while (*query != '\0') {
      const char *ampersand = strchr(query, '&');
      size_t length = ampersand == NULL ? strlen(query) : (size_t)(ampersand - query);
      if (length > 0) {
        const char *equals = memchr(query, '=', length);
        size_t name_length = equals == NULL ? length : (size_t)(equals - query);
        const char *value = equals == NULL ? "" : equals + 1;
        size_t value_length = equals == NULL ? 0 : length - name_length - 1;
        char raw_name[VALUE_CAP];
        char raw_value[VALUE_CAP];
        if (copy_text(raw_name, sizeof raw_name, query, name_length) != 0)
          return -1;
        if (copy_text(raw_value, sizeof raw_value, value, value_length) != 0)
          return -1;
        if (used >= PAIRS_CAP)
          return -1;
        if (percent_decode(raw_name, pairs[used].name, NAME_CAP) != 0)
          return -1;
        if (percent_decode(raw_value, pairs[used].value, VALUE_CAP) != 0)
          return -1;
        used++;
      }
      if (ampersand == NULL)
        break;
      query = ampersand + 1;
    }
  }
  *count = used;
  return 0;
}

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

static int occurrence_count(const struct Pair *pairs, int count, const char *name) {
  int seen = 0;
  for (int i = 0; i < count; i++)
    if (strcmp(pairs[i].name, name) == 0)
      seen++;
  return seen;
}

static int expect_pair(const struct Pair *pairs, int count, const char *name,
                       const char *value, char *why, size_t why_capacity) {
  int seen = 0;
  const char *actual = NULL;
  for (int i = 0; i < count; i++) {
    if (strcmp(pairs[i].name, name) == 0) {
      seen++;
      actual = pairs[i].value;
    }
  }
  if (seen == 0) {
    snprintf(why, why_capacity, "%s is absent", name);
    return -1;
  }
  if (seen > 1) {
    snprintf(why, why_capacity, "%s appears %d times", name, seen);
    return -1;
  }
  if (strcmp(actual, value) != 0) {
    snprintf(why, why_capacity, "%s is \"%s\", expected \"%s\"", name, actual, value);
    return -1;
  }
  return 0;
}

static int expect_absent(const struct Pair *pairs, int count, const char *name,
                         char *why, size_t why_capacity) {
  int seen = occurrence_count(pairs, count, name);
  if (seen != 0) {
    snprintf(why, why_capacity, "%s is present %d time(s) but must be absent", name, seen);
    return -1;
  }
  return 0;
}

static int is_known_query_name(const char *name) {
  static const char *known[] = {
      "list-type", "prefix", "delimiter", "max-keys",
      "start-after", "continuation-token", "fetch-owner"};
  for (size_t i = 0; i < sizeof known / sizeof known[0]; i++)
    if (strcmp(name, known[i]) == 0)
      return 1;
  return 0;
}

/* Check the parsed request fields for page `index` (zero-based). */
static int validate_cursor_request(int index, const char *method,
                                   const char *target, const struct Pair *pairs,
                                   int count, char *why, size_t why_capacity) {
  if (strcmp(method, "GET") != 0) {
    snprintf(why, why_capacity, "method is %s, expected GET", method);
    return -1;
  }
  size_t path_length = strcspn(target, "?");
  if (path_length != strlen("/bucket") || memcmp(target, "/bucket", path_length) != 0) {
    snprintf(why, why_capacity, "path is not /bucket");
    return -1;
  }
  for (int i = 0; i < count; i++) {
    if (!is_known_query_name(pairs[i].name)) {
      snprintf(why, why_capacity, "unexpected query field \"%.120s\"", pairs[i].name);
      return -1;
    }
  }
  if (expect_pair(pairs, count, "list-type", "2", why, why_capacity) != 0)
    return -1;
  if (expect_pair(pairs, count, "prefix", "photos/", why, why_capacity) != 0)
    return -1;
  if (expect_pair(pairs, count, "delimiter", "/", why, why_capacity) != 0)
    return -1;
  if (expect_pair(pairs, count, "max-keys", "2", why, why_capacity) != 0)
    return -1;
  if (index == 0) {
    if (expect_pair(pairs, count, "start-after", "photos/2024/", why, why_capacity) != 0)
      return -1;
    if (expect_absent(pairs, count, "continuation-token", why, why_capacity) != 0)
      return -1;
  } else {
    const char *token = index == 1 ? "token-A" : "token-B";
    if (expect_pair(pairs, count, "continuation-token", token, why, why_capacity) != 0)
      return -1;
    if (expect_absent(pairs, count, "start-after", why, why_capacity) != 0)
      return -1;
  }
  if (expect_absent(pairs, count, "fetch-owner", why, why_capacity) != 0)
    return -1;
  if (count != 5) {
    snprintf(why, why_capacity, "the request carries %d query fields, expected 5", count);
    return -1;
  }
  return 0;
}

static int send_xml(int fd, int status, const char *body) {
  char head[512];
  int written = snprintf(head, sizeof head,
                         "HTTP/1.1 %d %s\r\nContent-Type: application/xml\r\n"
                         "Content-Length: %zu\r\nConnection: close\r\n\r\n",
                         status, status == 200 ? "OK" : "Bad Request", strlen(body));
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)written) != 0)
    return -1;
  return send_all(fd, body, strlen(body));
}

static int send_rejection(int fd, const char *message) {
  char body[1024];
  int written = snprintf(body, sizeof body,
                         "<Error><Code>InvalidArgument</Code>"
                         "<Message>%s</Message></Error>",
                         message);
  if (written < 0 || (size_t)written >= sizeof body)
    return -1;
  fprintf(stderr, "peer: %s\n", message);
  return send_xml(fd, 400, body);
}

/* Accept one request, check its parsed fields against the scripted page `index`, and serve
 * `body`. A rejected binding is reported to the consumer as an S3 <Error> document. */
static int serve_checked(int listener, int index, const char *body) {
  int client = accept(listener, NULL, NULL);
  if (client < 0) {
    perror("peer: accept");
    return 1;
  }
  unsigned char buffer[HEAD_CAP];
  size_t head_length = 0;
  size_t have = 0;
  if (read_head(client, buffer, sizeof buffer, &head_length, &have) != 0) {
    fprintf(stderr, "peer: no complete request head\n");
    close(client);
    return 1;
  }
  char method[16];
  char target[2048];
  if (request_line(buffer, head_length, method, sizeof method,
                   target, sizeof target) != 0) {
    send_rejection(client, "the request line is unreadable");
    close(client);
    return 1;
  }
  struct Pair pairs[PAIRS_CAP];
  int count = 0;
  if (parse_query(target, pairs, &count) != 0) {
    send_rejection(client, "the request query is unreadable");
    close(client);
    return 1;
  }
  char why[512];
  if (validate_cursor_request(index, method, target, pairs, count,
                              why, sizeof why) != 0) {
    char message[768];
    snprintf(message, sizeof message, "request %d: %s", index + 1, why);
    send_rejection(client, message);
    close(client);
    return 1;
  }
  int status = send_xml(client, 200, body);
  close(client);
  if (status != 0) {
    fprintf(stderr, "peer: page %d was not written\n", index + 1);
    return 1;
  }
  return 0;
}

static int serve_direct(int listener) {
  return serve_checked(listener, 0, page_one);
}

static int serve_cursor(int listener) {
  static const char *pages[] = {page_one, page_two, page_three};
  for (int index = 0; index < 3; index++)
    if (serve_checked(listener, index, pages[index]) != 0)
      return 1;
  return 0;
}

static int serve_single_body(int listener, const char *body) {
  int client = accept(listener, NULL, NULL);
  if (client < 0) {
    perror("peer: accept");
    return 1;
  }
  unsigned char buffer[HEAD_CAP];
  size_t head_length = 0;
  size_t have = 0;
  if (read_head(client, buffer, sizeof buffer, &head_length, &have) != 0) {
    fprintf(stderr, "peer: no complete request head\n");
    close(client);
    return 1;
  }
  int status = send_xml(client, 200, body);
  close(client);
  return status == 0 ? 0 : 1;
}

int main(int argc, char **argv) {
  if (argc != 2) {
    fprintf(stderr, "usage: peer direct|cursor|malformed|truncated\n");
    return 2;
  }
  const char *mode = argv[1];
  int direct_mode = strcmp(mode, "direct") == 0;
  int cursor_mode = strcmp(mode, "cursor") == 0;
  int malformed_mode = strcmp(mode, "malformed") == 0;
  int truncated_mode = strcmp(mode, "truncated") == 0;
  if (!direct_mode && !cursor_mode && !malformed_mode && !truncated_mode) {
    fprintf(stderr, "peer: unknown mode %s\n", mode);
    return 2;
  }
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
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("peer: getsockname");
    close(listener);
    return 1;
  }
  if (listen(listener, 4) != 0) {
    perror("peer: listen");
    close(listener);
    return 1;
  }
  printf("PORT %u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);

  int status;
  if (direct_mode)
    status = serve_direct(listener);
  else if (cursor_mode)
    status = serve_cursor(listener);
  else if (malformed_mode)
    status = serve_single_body(listener, malformed_body);
  else
    status = serve_single_body(listener, truncated_body);

  close(listener);
  return status == 0 ? 0 : 1;
}
