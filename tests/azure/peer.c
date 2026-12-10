/*
 * The scripted loopback peer for the Azure client contract.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, and serves the connections the
 * consumer's transport opens. It never resolves a name and contacts no public network.
 *
 * Usage: peer <mode> <capture-path> <fixtures-directory>
 *
 * Control pipe (stdin), one command per line:
 *
 *   AUTH <value>      the Authorization the next request must carry; compared in memory only
 *   SIGRAW1 <value>   the first synthetic raw signature, substituted into the response body
 *   SIGENC1 <value>   its canonical percent-encoded spelling
 *   SIGMIX1 <value>   its mixed-case valid percent-encoding
 *   SIGMIXENT1 <value> its XML-entity percent spelling
 *   SIGDOUBLE1 <value> its lower-case double encoding
 *   SIGENT1 <value>   its XML-entity raw spelling
 *   BODYHEX <hex>     the exact prepared response body for the next exchange; decoded in
 *                     memory and never printed or captured
 *   COUNT             print `COUNT <n>`: requests served since the last reset
 *   RESET             set the served-request count to zero and print `RESET`
 *   FINISH            write the capture, print `DONE`, and exit
 *
 * Capture records, one `REQUEST <n>` block per served exchange:
 *
 *   REQUEST <n>
 *   METHOD <method>
 *   TARGET <request-target, every `sig` query value redacted>
 *   HEADER <lowercased-name> <value>   (only the fields this contract observes)
 *   LENGTH <received body bytes>
 *   BODY <lowercase hex of the received body>
 *   AUTH exact|mismatch|absent
 *
 * The capture never contains Authorization, the credential, a SAS signature, or a substituted
 * value. The synthetic signature values are used in memory, never logged, saved, or printed.
 *
 * Modes:
 *   put               201 after reading the declared body
 *   put-etag          201 after reading the declared body, carrying a fixed quoted ETag
 *   get               200 with an ETag, a content type, and the five bytes `hello`
 *   head              200 with an ETag, a content type, and a declared length of 11, no body
 *   delete            204
 *   blocks            three 201 answers: two block stages then one block-list commit
 *   create            201
 *   list              page 1 then page 2 from the container fixtures
 *   list-blobs-prefix-delimiter
 *                     200 with the fixed prefix/delimiter List Blobs page
 *   list-blobs-continuation
 *                     200 with page 1 then page 2 of the continuation fixtures
 *   list-blobs-versions
 *                     200 with the fixed versioned List Blobs page
 *   delete-container  204
 *   error-404         404 with the fixed BlobNotFound document
 *   error-404-empty   404 with no body and no provider document
 *   error-412-empty   412 with no body and no provider document
 *   error-409-empty   409 with no body and no provider document
 *   close             validate and record one request, then close with no response
 *   unsupported       204 for any request (the direct-transport probe and any stray send)
 *   listbuckets       204 for any request
 *   sas-invalid       204 for any request
 *   sas-error         403 with the substituted authorization-error document, fixed length
 *   sas-stream        403 with that document, chunked across all six signature spellings
 *   sas-ambiguous     403 with the exact BODYHEX-prepared bytes, never captured
 *   unexpected-root   403 with the fixed non-Error document
 *   sas-transport     malformed status/head (twice), then a malformed chunk-size line
 *   bounded-drain     403 with exactly maxDocumentBytes + 1 body bytes, reporting WROTE <n>
 *                     or a finite WRITE-FAILED <n>
 *   get-gated        200 with Content-Length 4; A, GATE-READY, 5s wait for RELEASE-REMAINDER
 *                    then GATE-RELEASED/Z13, or GATE-TIMEOUT/Z13 so the reader cannot hang
 *   sas-utf16-error  403 with the exact BODYHEX-prepared UTF-16LE bytes, never captured
 */

#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define HEAD_CAP 65536u
#define BODY_CAP (1024u * 1024u)
#define LINE_CAP 8192u
#define MAX_AUTH 16
#define STR_CAP 4096u
#define FIXTURE_CAP 65536u
#define B13_DRAIN_LIMIT 8388608u

static unsigned char g_body[BODY_CAP];
static unsigned char g_fixture[FIXTURE_CAP];
static unsigned char g_response[FIXTURE_CAP];
static char g_line[LINE_CAP];

static char g_auth[MAX_AUTH][STR_CAP];
static int g_auth_count = 0;
static int g_auth_used = 0;

static char g_raw1[STR_CAP] = "";
static char g_enc1[STR_CAP] = "";
static char g_ent1[STR_CAP] = "";
static char g_mix1[STR_CAP] = "";
static char g_mixent1[STR_CAP] = "";
static char g_double1[STR_CAP] = "";
static unsigned char g_prepared_body[FIXTURE_CAP];
static size_t g_prepared_length = 0;

static FILE *g_capture = NULL;
static int g_served = 0;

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

/* Read one line from a pipe. Returns 1 on a line, 0 on end of file, -1 on error. */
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

/* The headers this contract observes. Authorization is handled separately and never captured. */
static int observed_header(const char *name) {
  static const char *names[] = {
      "x-ms-version", "x-ms-date", "x-ms-blob-type", "content-type",
      "content-length", "if-match", "if-none-match"};
  for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
    if (strcasecmp(name, names[i]) == 0)
      return 1;
  }
  return 0;
}

/* Write the request target with every `sig` query value replaced, so a bearer value cannot
   reach the capture. The parameter name itself is safe. */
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

/* Compare the received Authorization with the queued expectation. 1 exact, 0 mismatch; a
   present value with no queued expectation is a mismatch, because the contract expected no
   Authorization field. Whether a field was present is recorded separately from this value. */
static int compare_authorization(const char *received) {
  if (g_auth_used >= g_auth_count)
    return 0;
  int exact = strcmp(received, g_auth[g_auth_used]) == 0;
  g_auth_used++;
  return exact ? 1 : 0;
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
                           int *auth_state) {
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
  write_target(out, target);

  *declared = -1;
  *auth_state = 0; /* absent until an Authorization field is seen */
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
      *auth_state = compare_authorization(value) == 1 ? 1 : 2;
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

static int respond_simple(int fd, const char *head) {
  return send_all(fd, head, strlen(head));
}

static int respond_meta(int fd, int code, const char *reason, const char *extra,
                        long declared, const unsigned char *body, size_t body_length) {
  char head[1024];
  int length = snprintf(head, sizeof head,
                        "HTTP/1.1 %d %s\r\n%sContent-Length: %ld\r\n\r\n",
                        code, reason, extra, declared);
  if (length < 0 || (size_t)length >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)length) != 0)
    return -1;
  if (body_length > 0)
    return send_all(fd, body, body_length);
  return 0;
}

static int load_fixture(const char *fixtures, const char *name,
                        unsigned char *out, size_t capacity, size_t *length) {
  char path[4096];
  int made = snprintf(path, sizeof path, "%s/%s", fixtures, name);
  if (made < 0 || (size_t)made >= sizeof path)
    return -1;
  FILE *file = fopen(path, "rb");
  if (file == NULL)
    return -1;
  size_t got = fread(out, 1, capacity, file);
  int failed = ferror(file);
  fclose(file);
  if (failed)
    return -1;
  *length = got;
  return 0;
}

/* Replace each token with its value, in one pass, so a substituted value is never scanned
   again for another token. */
static int substitute_many(const unsigned char *input, size_t input_length,
                           const char **tokens, const char **values, int count,
                           unsigned char *out, size_t capacity, size_t *output_length) {
  size_t used = 0;
  size_t at = 0;
  while (at < input_length) {
    int matched = 0;
    for (int i = 0; i < count; i++) {
      size_t token_length = strlen(tokens[i]);
      if (token_length > 0 && at + token_length <= input_length &&
          memcmp(input + at, tokens[i], token_length) == 0) {
        size_t value_length = strlen(values[i]);
        if (used + value_length >= capacity)
          return -1;
        memcpy(out + used, values[i], value_length);
        used += value_length;
        at += token_length;
        matched = 1;
        break;
      }
    }
    if (!matched) {
      if (used + 1 >= capacity)
        return -1;
      out[used++] = input[at++];
    }
  }
  *output_length = used;
  return 0;
}

static long find_bytes(const unsigned char *haystack, size_t haystack_length,
                       const char *needle) {
  size_t needle_length = strlen(needle);
  if (needle_length == 0 || needle_length > haystack_length)
    return -1;
  for (size_t i = 0; i + needle_length <= haystack_length; i++) {
    if (memcmp(haystack + i, needle, needle_length) == 0)
      return (long)i;
  }
  return -1;
}

static int send_chunk(int fd, const unsigned char *data, size_t length) {
  char head[64];
  int made = snprintf(head, sizeof head, "%zx\r\n", length);
  if (made < 0 || (size_t)made >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)made) != 0)
    return -1;
  if (length > 0 && send_all(fd, data, length) != 0)
    return -1;
  return send_all(fd, "\r\n", 2);
}

/* A 403 whose body is chunked with boundaries inside the raw, canonical, XML-entity raw,
   mixed-case percent, XML-entity percent, and double-encoded spellings, so the client must
   drain the whole document before it can scrub and decode it. A missing marker or unusable cut
   fails the exchange closed, with no response. */
static int respond_chunked_403(int fd, const unsigned char *body, size_t length) {
  long raw_at = find_bytes(body, length, g_raw1);
  long canonical_at = find_bytes(body, length, g_enc1);
  long entity_at = find_bytes(body, length, g_ent1);
  long mixed_at = find_bytes(body, length, g_mix1);
  long mixed_entity_at = find_bytes(body, length, g_mixent1);
  long double_at = find_bytes(body, length, g_double1);
  if (length < 10 || raw_at < 2 || canonical_at < 2 || entity_at < 2 ||
      mixed_at < 2 || mixed_entity_at < 2 || double_at < 2)
    return -1;
  size_t cuts[6] = {(size_t)raw_at + 2, (size_t)canonical_at + 2,
                    (size_t)entity_at + 2, (size_t)mixed_at + 2,
                    (size_t)mixed_entity_at + 2, (size_t)double_at + 2};
  for (int i = 1; i < 6; i++) {
    size_t key = cuts[i];
    int j = i - 1;
    while (j >= 0 && cuts[j] > key) {
      cuts[j + 1] = cuts[j];
      j--;
    }
    cuts[j + 1] = key;
  }
  if (cuts[0] < 1 || cuts[1] <= cuts[0] || cuts[2] <= cuts[1] ||
      cuts[3] <= cuts[2] || cuts[4] <= cuts[3] || cuts[5] <= cuts[4] ||
      cuts[5] >= length)
    return -1;

  static const char head[] =
      "HTTP/1.1 403 Forbidden\r\n"
      "Content-Type: application/xml\r\n"
      "Transfer-Encoding: chunked\r\n"
      "\r\n";
  if (send_all(fd, head, sizeof head - 1) != 0)
    return -1;
  size_t previous = 0;
  for (int i = 0; i < 6; i++) {
    if (send_chunk(fd, body + previous, cuts[i] - previous) != 0)
      return -1;
    previous = cuts[i];
  }
  if (send_chunk(fd, body + previous, length - previous) != 0)
    return -1;
  return send_all(fd, "0\r\n\r\n", 5);
}

/* A 200 with the first body byte, then the remainder held behind a bounded gate. On expiry
   the peer reports GATE-TIMEOUT and sends the remainder so the consumer cannot hang. */
static int respond_gated(int fd) {
  static const char head[] =
      "HTTP/1.1 200 OK\r\n"
      "Content-Type: application/octet-stream\r\n"
      "Content-Length: 4\r\n"
      "\r\n";
  if (send_all(fd, head, sizeof head - 1) != 0)
    return -1;
  if (send_all(fd, "A", 1) != 0)
    return -1;
  printf("GATE-READY\n");
  fflush(stdout);
  struct pollfd pending = {.fd = STDIN_FILENO, .events = POLLIN, .revents = 0};
  int ready = poll(&pending, 1, 5000);
  if (ready <= 0) {
    printf("GATE-TIMEOUT\n");
    fflush(stdout);
    if (send_all(fd, "Z13", 3) != 0)
      return -1;
    return 0;
  }
  char line[128];
  int got = read_line(STDIN_FILENO, line, sizeof line);
  if (got <= 0)
    return -1;
  if (strcmp(line, "RELEASE-REMAINDER") != 0)
    return -1;
  printf("GATE-RELEASED\n");
  fflush(stdout);
  if (send_all(fd, "Z13", 3) != 0)
    return -1;
  return 0;
}

static int hex_digit(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

static int decode_hex(const char *text, unsigned char *out, size_t capacity, size_t *length) {
  size_t used = 0;
  size_t text_length = strlen(text);
  if (text_length % 2 != 0)
    return -1;
  for (size_t i = 0; i < text_length; i += 2) {
    int hi = hex_digit(text[i]);
    int lo = hex_digit(text[i + 1]);
    if (hi < 0 || lo < 0 || used >= capacity)
      return -1;
    out[used++] = (unsigned char)((hi << 4) | lo);
  }
  *length = used;
  return 0;
}

/* Serve the exact response body supplied through the private BODYHEX control. The bytes are
   held in memory only; they are never printed or written to the capture. */
static int respond_prepared_body(int fd) {
  if (g_prepared_length == 0)
    return -1;
  return respond_meta(fd, 403, "Forbidden", "Content-Type: application/xml\r\n",
                      (long)g_prepared_length, g_prepared_body, g_prepared_length);
}

static int respond_for(int fd, const char *mode, int index, const char *fixtures) {
  if (strcmp(mode, "get-gated") == 0)
    return respond_gated(fd);
  if (strcmp(mode, "sas-utf16-error") == 0 || strcmp(mode, "sas-ambiguous") == 0)
    return respond_prepared_body(fd);
  if (strcmp(mode, "put") == 0 || strcmp(mode, "blocks") == 0 ||
      strcmp(mode, "create") == 0) {
    return respond_meta(fd, 201, "Created", "", 0, NULL, 0);
  }
  if (strcmp(mode, "put-etag") == 0) {
    return respond_meta(fd, 201, "Created",
                        "ETag: \"put-etag-1\"\r\n", 0, NULL, 0);
  }
  if (strcmp(mode, "get") == 0) {
    static const unsigned char hello[] = "hello";
    return respond_meta(fd, 200, "OK",
                        "ETag: \"get-etag-1\"\r\n"
                        "Content-Type: application/octet-stream\r\n",
                        5, hello, sizeof hello - 1);
  }
  if (strcmp(mode, "head") == 0) {
    return respond_meta(fd, 200, "OK",
                        "ETag: \"head-etag-1\"\r\n"
                        "Content-Type: application/octet-stream\r\n",
                        11, NULL, 0);
  }
  if (strcmp(mode, "delete") == 0 || strcmp(mode, "delete-container") == 0) {
    return respond_simple(fd, "HTTP/1.1 204 No Content\r\n\r\n");
  }
  if (strcmp(mode, "list") == 0) {
    const char *name = index == 0 ? "containers-page-1.xml" : "containers-page-2.xml";
    size_t length = 0;
    if (load_fixture(fixtures, name, g_fixture, sizeof g_fixture, &length) != 0)
      return -1;
    return respond_meta(fd, 200, "OK", "Content-Type: application/xml\r\n",
                        (long)length, g_fixture, length);
  }
  if (strcmp(mode, "list-blobs-prefix-delimiter") == 0) {
    size_t length = 0;
    if (load_fixture(fixtures, "list-blobs-prefix-delimiter.xml", g_fixture,
                     sizeof g_fixture, &length) != 0)
      return -1;
    return respond_meta(fd, 200, "OK", "Content-Type: application/xml\r\n",
                        (long)length, g_fixture, length);
  }
  if (strcmp(mode, "list-blobs-continuation") == 0) {
    const char *name = index == 0 ? "list-blobs-continuation-page-1.xml"
                                  : "list-blobs-continuation-page-2.xml";
    size_t length = 0;
    if (load_fixture(fixtures, name, g_fixture, sizeof g_fixture, &length) != 0)
      return -1;
    return respond_meta(fd, 200, "OK", "Content-Type: application/xml\r\n",
                        (long)length, g_fixture, length);
  }
  if (strcmp(mode, "list-blobs-versions") == 0) {
    size_t length = 0;
    if (load_fixture(fixtures, "list-blobs-versions.xml", g_fixture,
                     sizeof g_fixture, &length) != 0)
      return -1;
    return respond_meta(fd, 200, "OK", "Content-Type: application/xml\r\n",
                        (long)length, g_fixture, length);
  }
  if (strcmp(mode, "error-404") == 0) {
    size_t length = 0;
    if (load_fixture(fixtures, "blob-not-found.xml", g_fixture, sizeof g_fixture,
                     &length) != 0)
      return -1;
    return respond_meta(fd, 404, "Not Found", "Content-Type: application/xml\r\n",
                        (long)length, g_fixture, length);
  }
  if (strcmp(mode, "error-404-empty") == 0) {
    return respond_meta(fd, 404, "Not Found", "Content-Type: application/xml\r\n",
                        0, NULL, 0);
  }
  if (strcmp(mode, "error-412-empty") == 0) {
    return respond_meta(fd, 412, "Precondition Failed",
                        "Content-Type: application/xml\r\n", 0, NULL, 0);
  }
  if (strcmp(mode, "error-409-empty") == 0) {
    return respond_meta(fd, 409, "Conflict", "Content-Type: application/xml\r\n",
                        0, NULL, 0);
  }
  if (strcmp(mode, "unexpected-root") == 0) {
    size_t length = 0;
    if (load_fixture(fixtures, "unexpected-root.xml", g_fixture,
                     sizeof g_fixture, &length) != 0)
      return -1;
    return respond_meta(fd, 403, "Forbidden", "Content-Type: application/xml\r\n",
                        (long)length, g_fixture, length);
  }
  if (strcmp(mode, "sas-error") == 0) {
    size_t length = 0;
    if (load_fixture(fixtures, "authorization-error.xml", g_fixture,
                     sizeof g_fixture, &length) != 0)
      return -1;
    const char *tokens[6] = {"@RAW1@", "@ENC1@", "@ENT1@", "@MIX1@", "@MIXENT1@",
                             "@DOUBLE1@"};
    const char *values[6] = {g_raw1, g_enc1, g_ent1, g_mix1, g_mixent1, g_double1};
    size_t response_length = 0;
    if (substitute_many(g_fixture, length, tokens, values, 6, g_response,
                        sizeof g_response, &response_length) != 0)
      return -1;
    return respond_meta(fd, 403, "Forbidden", "Content-Type: application/xml\r\n",
                        (long)response_length, g_response, response_length);
  }
  if (strcmp(mode, "sas-stream") == 0) {
    size_t length = 0;
    if (load_fixture(fixtures, "authorization-error.xml", g_fixture,
                     sizeof g_fixture, &length) != 0)
      return -1;
    const char *tokens[6] = {"@RAW1@", "@ENC1@", "@ENT1@", "@MIX1@", "@MIXENT1@",
                             "@DOUBLE1@"};
    const char *values[6] = {g_raw1, g_enc1, g_ent1, g_mix1, g_mixent1, g_double1};
    size_t response_length = 0;
    if (substitute_many(g_fixture, length, tokens, values, 6, g_response,
                        sizeof g_response, &response_length) != 0)
      return -1;
    return respond_chunked_403(fd, g_response, response_length);
  }
  if (strcmp(mode, "sas-transport") == 0) {
    if (index < 2) {
      char head[1024];
      int made = snprintf(head, sizeof head, "HTTP/1.1 4O3 %s\r\n\r\n", g_raw1);
      if (made < 0 || (size_t)made >= sizeof head)
        return -1;
      return send_all(fd, head, (size_t)made);
    }
    static const char head[] =
        "HTTP/1.1 403 Forbidden\r\n"
        "Content-Type: application/xml\r\n"
        "Transfer-Encoding: chunked\r\n"
        "\r\n";
    if (send_all(fd, head, sizeof head - 1) != 0)
      return -1;
    if (send_all(fd, g_raw1, strlen(g_raw1)) != 0)
      return -1;
    return send_all(fd, "\r\n", 2);
  }
  if (strcmp(mode, "bounded-drain") == 0) {
    /* A small send buffer bounds how much the kernel can absorb, and a bounded send timeout
       turns a stalled write into a finite WRITE-FAILED report. The WROTE count is complete
       response-write evidence; read-to-EOF and the retained-byte bound are established by
       source review. Every failure path emits exactly one finite report. */
    int send_buffer = 16384;
    if (setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &send_buffer, sizeof send_buffer) != 0) {
      printf("WRITE-FAILED 0\n");
      fflush(stdout);
      return -1;
    }
    struct timeval send_timeout = {.tv_sec = 5, .tv_usec = 0};
    if (setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &send_timeout, sizeof send_timeout) != 0) {
      printf("WRITE-FAILED 0\n");
      fflush(stdout);
      return -1;
    }
    static const char head[] =
        "HTTP/1.1 403 Forbidden\r\n"
        "Content-Type: application/xml\r\n"
        "Transfer-Encoding: chunked\r\n"
        "\r\n";
    if (send_all(fd, head, sizeof head - 1) != 0) {
      printf("WRITE-FAILED 0\n");
      fflush(stdout);
      return -1;
    }
    static unsigned char filler[65536];
    memset(filler, 'A', sizeof filler);
    size_t remaining = B13_DRAIN_LIMIT + 1u;
    size_t written = 0;
    while (remaining > 0) {
      size_t chunk = remaining < sizeof filler ? remaining : sizeof filler;
      if (send_chunk(fd, filler, chunk) != 0) {
        printf("WRITE-FAILED %zu\n", written);
        fflush(stdout);
        return -1;
      }
      written += chunk;
      remaining -= chunk;
    }
    if (send_all(fd, "0\r\n\r\n", 5) != 0) {
      printf("WRITE-FAILED %zu\n", written);
      fflush(stdout);
      return -1;
    }
    printf("WROTE %zu\n", written);
    fflush(stdout);
    return 0;
  }
  if (strcmp(mode, "unsupported") == 0 || strcmp(mode, "listbuckets") == 0 ||
      strcmp(mode, "sas-invalid") == 0) {
    return respond_simple(fd, "HTTP/1.1 204 No Content\r\n\r\n");
  }
  return -1;
}

/* Serve one accepted connection. */
static int serve_one(int listener, const char *mode, const char *fixtures) {
  int client = accept(listener, NULL, NULL);
  if (client < 0)
    return -1;

  unsigned char buffer[HEAD_CAP];
  size_t head_length = 0;
  size_t have = 0;
  if (read_head(client, buffer, sizeof buffer, &head_length, &have) != 0) {
    fprintf(stderr, "peer: no complete request head\n");
    close(client);
    return -1;
  }

  fprintf(g_capture, "REQUEST %d\n", g_served + 1);
  long declared = -1;
  int auth_state = 0;
  if (observe_request(g_capture, buffer, head_length, &declared, &auth_state) != 0) {
    fprintf(stderr, "peer: malformed request head\n");
    close(client);
    return -1;
  }
  size_t received = 0;
  if (read_body(client, buffer, head_length, have, declared, g_body, &received) != 0) {
    fprintf(stderr, "peer: request body ended before its declaration\n");
    close(client);
    return -1;
  }
  write_body_record(g_capture, g_body, received);
  fprintf(g_capture, "AUTH %s\n",
          auth_state == 1 ? "exact" : auth_state == 2 ? "mismatch" : "absent");
  fflush(g_capture);
  int index = g_served;
  g_served++;

  int status = 0;
  if (strcmp(mode, "close") == 0) {
    /* Accept, record, and close without a response: the consumer must see a transport
       failure rather than a decoded status. */
    close(client);
    return 0;
  }
  status = respond_for(client, mode, index, fixtures);
  close(client);
  return status;
}

static void enqueue_auth(const char *value) {
  if (g_auth_count < MAX_AUTH) {
    snprintf(g_auth[g_auth_count], STR_CAP, "%s", value);
    g_auth_count++;
  }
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
  printf("PORT %d\n", (int)ntohs(address.sin_port));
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
    /* Control first: an expectation queued before the operation connects must be consumed
       before the request it describes is accepted. */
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
      } else if (strcmp(g_line, "COUNT") == 0) {
        printf("COUNT %d\n", g_served);
        fflush(stdout);
      } else if (strcmp(g_line, "RESET") == 0) {
        g_served = 0;
        printf("RESET\n");
        fflush(stdout);
      } else if (strncmp(g_line, "AUTH ", 5) == 0) {
        enqueue_auth(g_line + 5);
      } else if (strncmp(g_line, "SIGRAW1 ", 8) == 0) {
        snprintf(g_raw1, STR_CAP, "%s", g_line + 8);
      } else if (strncmp(g_line, "SIGENC1 ", 8) == 0) {
        snprintf(g_enc1, STR_CAP, "%s", g_line + 8);
      } else if (strncmp(g_line, "SIGMIX1 ", 8) == 0) {
        snprintf(g_mix1, STR_CAP, "%s", g_line + 8);
      } else if (strncmp(g_line, "SIGMIXENT1 ", 11) == 0) {
        snprintf(g_mixent1, STR_CAP, "%s", g_line + 11);
      } else if (strncmp(g_line, "SIGDOUBLE1 ", 11) == 0) {
        snprintf(g_double1, STR_CAP, "%s", g_line + 11);
      } else if (strncmp(g_line, "BODYHEX ", 8) == 0) {
        size_t length = 0;
        if (decode_hex(g_line + 8, g_prepared_body, sizeof g_prepared_body, &length) == 0)
          g_prepared_length = length;
      } else if (strncmp(g_line, "SIGENT1 ", 8) == 0) {
        snprintf(g_ent1, STR_CAP, "%s", g_line + 8);
      }
      continue;
    }
    if (pending[1].revents & POLLIN) {
      if (serve_one(listener, mode, fixtures) != 0) {
        /* A refused or malformed exchange is recorded as served; the contract's assertions
           report it rather than hiding it. */
      }
      continue;
    }
    if (pending[0].revents & (POLLERR | POLLNVAL)) {
      break;
    }
    if (pending[1].revents & (POLLERR | POLLNVAL)) {
      break;
    }
  }

  finish();
  close(listener);
  return 1;
}
