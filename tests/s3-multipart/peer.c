/*
 * The B6-local scripted loopback peer for the multipart lifecycle contract.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, serves the scripted exchanges,
 * and exits. It never resolves a name or contacts the public network.
 *
 * Usage: peer <mode> <capture-path>
 *
 * Before answering each request it writes a capture of that request:
 *
 *   METHOD <method>
 *   TARGET <request-target>
 *   HEADER <lowercased-name> <value>      (only the headers this contract observes)
 *   SIGNED <lowercased-name>              (one per SignedHeaders entry)
 *   LENGTH <received body bytes>
 *   BODY <lowercase hex of the received body>
 *
 * `upload-retry` serves two sequential connections and writes `<capture-path>.1` and
 * `<capture-path>.2`. Every other mode serves one connection and writes `<capture-path>`.
 *
 * The capture never includes Authorization, the signature, the credential scope, the access
 * key, or a session token: only the SignedHeaders *names* are extracted from Authorization,
 * and nothing else in it is observed or written.
 *
 * Modes:
 *   create                    200 InitiateMultipartUploadResult, UploadId `upload-123`
 *   create-error              503 InternalError `temporary create failure`
 *   upload                    200 ETag `"etag-part-7"`
 *   upload-part-copy          200 CopyPartResult whose ETag `"etag-copy-part-3"` differs from
 *                             the ETag response header, so the XML decode is observable
 *   error-501                 501 NotImplemented `<Error>` document, the answer an unimplemented
 *                             operation receives if it reaches the service
 *   upload-retry              first 503 InternalError `temporary part failure`, then 200
 *                             ETag `"etag-part-8"`
 *   complete                  200 OK with an empty body
 *   abort                     204 No Content
 *   abort-error               404 NoSuchUpload `The specified upload does not exist.`
 *   list-parts                200 one truncated page with parts 3 and 4 and next marker 4
 *   list-parts-missing-marker 200 truncated page without NextPartNumberMarker
 *   list-parts-error          404 NoSuchUpload `The specified upload does not exist.`
 *   list-uploads              200 one truncated uploads page with an upload row, a common
 *                             prefix, and both continuation markers
 *   list-uploads-missing-next-key
 *                             200 truncated uploads page without NextKeyMarker
 *   list-uploads-missing-next-upload-id
 *                             200 truncated uploads page without NextUploadIdMarker
 *   list-uploads-space-only-next-key
 *                             200 truncated uploads page whose NextKeyMarker is exactly one
 *                             space
 *   list-uploads-space-only-next-upload-id
 *                             200 truncated uploads page whose NextUploadIdMarker is exactly
 *                             one space
 *   list-uploads-nontruncated-missing-markers
 *                             200 complete uploads page with neither continuation-marker
 *                             element
 *   list-uploads-nontruncated-empty-markers
 *                             200 complete uploads page whose continuation-marker elements are
 *                             both explicitly empty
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

/* The headers this contract observes. Everything else, Authorization included, is not
   captured. */
static int observed_header(const char *name) {
  static const char *names[] = {"content-type", "content-length",
                                "x-amz-content-sha256", "x-amz-copy-source"};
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

/* Parse the request line and fields, writing the safe capture as it goes. Returns 0 on a
   complete head. `declared` receives Content-Length, or -1 when absent. */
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
    if (strcasecmp(name, "Authorization") == 0) {
      emit_signed_headers(out, value);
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

static int write_capture(FILE *out, const unsigned char *body, size_t received) {
  static const char hex[] = "0123456789abcdef";
  fprintf(out, "LENGTH %zu\n", received);
  fprintf(out, "BODY ");
  for (size_t i = 0; i < received; i++) {
    fputc(hex[body[i] >> 4], out);
    fputc(hex[body[i] & 0x0F], out);
  }
  fputc('\n', out);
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

static int respond_document(int fd, const char *document) {
  char head[512];
  int head_length = snprintf(
      head, sizeof head,
      "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\nContent-Length: %zu\r\n\r\n",
      strlen(document));
  if (head_length < 0 || (size_t)head_length >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)head_length) != 0)
    return -1;
  return send_all(fd, document, strlen(document));
}

static const char *const create_document =
    "<InitiateMultipartUploadResult>"
    "<Bucket>bucket</Bucket><Key>key</Key>"
    "<UploadId>upload-123</UploadId>"
    "</InitiateMultipartUploadResult>";

static const char *const copy_part_document =
    "<CopyPartResult><ETag>\"etag-copy-part-3\"</ETag>"
    "<LastModified>2024-01-02T03:04:05.000Z</LastModified></CopyPartResult>";

static const char *const list_parts_document =
    "<ListPartsResult>"
    "<Bucket>bucket</Bucket><Key>key</Key><UploadId>upload-123</UploadId>"
    "<PartNumberMarker>2</PartNumberMarker>"
    "<NextPartNumberMarker>4</NextPartNumberMarker>"
    "<MaxParts>2</MaxParts><IsTruncated>true</IsTruncated>"
    "<Part><PartNumber>3</PartNumber>"
    "<LastModified>2024-01-02T03:04:05.000Z</LastModified>"
    "<ETag>\"etag-part-3\"</ETag><Size>5242880</Size></Part>"
    "<Part><PartNumber>4</PartNumber>"
    "<LastModified>2024-01-02T03:04:06.000Z</LastModified>"
    "<ETag>\"etag-part-4\"</ETag><Size>17</Size></Part>"
    "</ListPartsResult>";

static const char *const list_parts_missing_marker_document =
    "<ListPartsResult>"
    "<Bucket>bucket</Bucket><Key>key</Key><UploadId>upload-123</UploadId>"
    "<PartNumberMarker>2</PartNumberMarker>"
    "<MaxParts>2</MaxParts><IsTruncated>true</IsTruncated>"
    "<Part><PartNumber>3</PartNumber>"
    "<LastModified>2024-01-02T03:04:05.000Z</LastModified>"
    "<ETag>\"etag-part-3\"</ETag><Size>5242880</Size></Part>"
    "</ListPartsResult>";

static const char *const list_uploads_document =
    "<ListMultipartUploadsResult>"
    "<Bucket>bucket</Bucket>"
    "<KeyMarker>after-key</KeyMarker>"
    "<UploadIdMarker>after-upload</UploadIdMarker>"
    "<NextKeyMarker>next-key</NextKeyMarker>"
    "<NextUploadIdMarker>next-upload</NextUploadIdMarker>"
    "<Prefix>prefix</Prefix>"
    "<Delimiter>.</Delimiter>"
    "<MaxUploads>7</MaxUploads>"
    "<IsTruncated>true</IsTruncated>"
    "<Upload><Key>prefix.item</Key><UploadId>upload-42</UploadId>"
    "<Initiated>2024-01-02T03:04:05.000Z</Initiated>"
    "<StorageClass>STANDARD</StorageClass></Upload>"
    "<CommonPrefixes><Prefix>prefix.group.</Prefix></CommonPrefixes>"
    "</ListMultipartUploadsResult>";

static const char *const list_uploads_missing_next_key_document =
    "<ListMultipartUploadsResult>"
    "<Bucket>bucket</Bucket>"
    "<NextUploadIdMarker>next-upload</NextUploadIdMarker>"
    "<IsTruncated>true</IsTruncated>"
    "<Upload><Key>prefix.item</Key><UploadId>upload-42</UploadId>"
    "<Initiated>2024-01-02T03:04:05.000Z</Initiated>"
    "<StorageClass>STANDARD</StorageClass></Upload>"
    "</ListMultipartUploadsResult>";

static const char *const list_uploads_missing_next_upload_id_document =
    "<ListMultipartUploadsResult>"
    "<Bucket>bucket</Bucket>"
    "<NextKeyMarker>next-key</NextKeyMarker>"
    "<IsTruncated>true</IsTruncated>"
    "<Upload><Key>prefix.item</Key><UploadId>upload-42</UploadId>"
    "<Initiated>2024-01-02T03:04:05.000Z</Initiated>"
    "<StorageClass>STANDARD</StorageClass></Upload>"
    "</ListMultipartUploadsResult>";

static const char *const list_uploads_space_only_next_key_document =
    "<ListMultipartUploadsResult>"
    "<Bucket>bucket</Bucket>"
    "<NextKeyMarker> </NextKeyMarker>"
    "<NextUploadIdMarker>next-upload</NextUploadIdMarker>"
    "<IsTruncated>true</IsTruncated>"
    "<Upload><Key>prefix.item</Key><UploadId>upload-42</UploadId>"
    "<Initiated>2024-01-02T03:04:05.000Z</Initiated>"
    "<StorageClass>STANDARD</StorageClass></Upload>"
    "</ListMultipartUploadsResult>";

static const char *const list_uploads_space_only_next_upload_id_document =
    "<ListMultipartUploadsResult>"
    "<Bucket>bucket</Bucket>"
    "<NextKeyMarker>next-key</NextKeyMarker>"
    "<NextUploadIdMarker> </NextUploadIdMarker>"
    "<IsTruncated>true</IsTruncated>"
    "<Upload><Key>prefix.item</Key><UploadId>upload-42</UploadId>"
    "<Initiated>2024-01-02T03:04:05.000Z</Initiated>"
    "<StorageClass>STANDARD</StorageClass></Upload>"
    "</ListMultipartUploadsResult>";

static const char *const list_uploads_nontruncated_missing_markers_document =
    "<ListMultipartUploadsResult>"
    "<Bucket>bucket</Bucket>"
    "<IsTruncated>false</IsTruncated>"
    "<Upload><Key>prefix.item</Key><UploadId>upload-42</UploadId>"
    "<Initiated>2024-01-02T03:04:05.000Z</Initiated>"
    "<StorageClass>STANDARD</StorageClass></Upload>"
    "</ListMultipartUploadsResult>";

static const char *const list_uploads_nontruncated_empty_markers_document =
    "<ListMultipartUploadsResult>"
    "<Bucket>bucket</Bucket>"
    "<NextKeyMarker></NextKeyMarker>"
    "<NextUploadIdMarker></NextUploadIdMarker>"
    "<IsTruncated>false</IsTruncated>"
    "<Upload><Key>prefix.item</Key><UploadId>upload-42</UploadId>"
    "<Initiated>2024-01-02T03:04:05.000Z</Initiated>"
    "<StorageClass>STANDARD</StorageClass></Upload>"
    "</ListMultipartUploadsResult>";

/* Answer the request the peer just captured. `attempt` is 1 for single-request modes and for
   the first `upload-retry` exchange, and 2 for the retry. */
static int respond_for_mode(int fd, const char *mode, int attempt) {
  if (strcmp(mode, "create") == 0) {
    return respond_document(fd, create_document);
  }
  if (strcmp(mode, "create-error") == 0) {
    return respond_error(fd, 503, "Service Unavailable", "InternalError",
                         "temporary create failure");
  }
  if (strcmp(mode, "upload") == 0) {
    return respond(fd, "HTTP/1.1 200 OK\r\n"
                       "ETag: \"etag-part-7\"\r\n"
                       "Content-Length: 0\r\n\r\n");
  }
  if (strcmp(mode, "upload-part-copy") == 0) {
    char head[512];
    int head_length = snprintf(
        head, sizeof head,
        "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\n"
        "ETag: \"header-etag-not-the-result\"\r\nContent-Length: %zu\r\n\r\n",
        strlen(copy_part_document));
    if (head_length < 0 || (size_t)head_length >= sizeof head)
      return -1;
    if (send_all(fd, head, (size_t)head_length) != 0)
      return -1;
    return send_all(fd, copy_part_document, strlen(copy_part_document));
  }
  if (strcmp(mode, "error-501") == 0) {
    return respond_error(fd, 501, "Not Implemented", "NotImplemented",
                         "This provider does not implement the operation.");
  }
  if (strcmp(mode, "upload-retry") == 0) {
    if (attempt == 1)
      return respond_error(fd, 503, "Service Unavailable", "InternalError",
                           "temporary part failure");
    return respond(fd, "HTTP/1.1 200 OK\r\n"
                       "ETag: \"etag-part-8\"\r\n"
                       "Content-Length: 0\r\n\r\n");
  }
  if (strcmp(mode, "complete") == 0) {
    return respond(fd, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
  }
  if (strcmp(mode, "abort") == 0) {
    return respond(fd, "HTTP/1.1 204 No Content\r\n\r\n");
  }
  if (strcmp(mode, "abort-error") == 0 ||
      strcmp(mode, "list-parts-error") == 0) {
    return respond_error(fd, 404, "Not Found", "NoSuchUpload",
                         "The specified upload does not exist.");
  }
  if (strcmp(mode, "list-parts") == 0) {
    return respond_document(fd, list_parts_document);
  }
  if (strcmp(mode, "list-parts-missing-marker") == 0) {
    return respond_document(fd, list_parts_missing_marker_document);
  }
  if (strcmp(mode, "list-uploads") == 0) {
    return respond_document(fd, list_uploads_document);
  }
  if (strcmp(mode, "list-uploads-missing-next-key") == 0) {
    return respond_document(fd, list_uploads_missing_next_key_document);
  }
  if (strcmp(mode, "list-uploads-missing-next-upload-id") == 0) {
    return respond_document(fd, list_uploads_missing_next_upload_id_document);
  }
  if (strcmp(mode, "list-uploads-space-only-next-key") == 0) {
    return respond_document(fd, list_uploads_space_only_next_key_document);
  }
  if (strcmp(mode, "list-uploads-space-only-next-upload-id") == 0) {
    return respond_document(fd, list_uploads_space_only_next_upload_id_document);
  }
  if (strcmp(mode, "list-uploads-nontruncated-missing-markers") == 0) {
    return respond_document(fd, list_uploads_nontruncated_missing_markers_document);
  }
  if (strcmp(mode, "list-uploads-nontruncated-empty-markers") == 0) {
    return respond_document(fd, list_uploads_nontruncated_empty_markers_document);
  }
  fprintf(stderr, "peer: unknown mode %s\n", mode);
  return -1;
}

/* Accept one connection, capture its request, and answer it. */
static int serve_one(int listener, const char *capture_path, const char *mode,
                     int attempt) {
  int client = accept(listener, NULL, NULL);
  if (client < 0) {
    perror("peer: accept");
    return -1;
  }

  unsigned char buffer[HEAD_CAP];
  size_t head_length = 0;
  size_t have = 0;
  if (read_head(client, buffer, sizeof buffer, &head_length, &have) != 0) {
    fprintf(stderr, "peer: no complete request head\n");
    close(client);
    return -1;
  }

  FILE *out = fopen(capture_path, "w");
  if (out == NULL) {
    fprintf(stderr, "peer: cannot open capture %s\n", capture_path);
    close(client);
    return -1;
  }
  long declared = -1;
  if (observe_request(out, buffer, head_length, &declared) != 0) {
    fprintf(stderr, "peer: malformed request head\n");
    fclose(out);
    close(client);
    return -1;
  }
  unsigned char body[BODY_CAP];
  size_t received = 0;
  if (read_body(client, buffer, head_length, have, declared, body, &received) != 0) {
    fprintf(stderr, "peer: request body ended before its declaration\n");
    fclose(out);
    close(client);
    return -1;
  }
  if (write_capture(out, body, received) != 0) {
    close(client);
    return -1;
  }

  int status = respond_for_mode(client, mode, attempt);
  close(client);
  return status;
}

static int print_port(int listener) {
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("peer: getsockname");
    return -1;
  }
  printf("PORT %d\n", (int)ntohs(address.sin_port));
  fflush(stdout);
  return 0;
}

int main(int argc, char **argv) {
  if (argc != 3) {
    fprintf(stderr, "usage: peer <mode> <capture-path>\n");
    return 2;
  }
  const char *mode = argv[1];
  const char *capture_path = argv[2];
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
  if (listen(listener, 2) != 0) {
    perror("peer: listen");
    close(listener);
    return 1;
  }
  if (print_port(listener) != 0) {
    close(listener);
    return 1;
  }

  int status = 0;
  if (strcmp(mode, "upload-retry") == 0) {
    char first[4096];
    char second[4096];
    if (snprintf(first, sizeof first, "%s.1", capture_path) >= (int)sizeof first ||
        snprintf(second, sizeof second, "%s.2", capture_path) >= (int)sizeof second) {
      fprintf(stderr, "peer: capture path too long\n");
      close(listener);
      return 1;
    }
    if (serve_one(listener, first, mode, 1) != 0)
      status = 1;
    if (status == 0 && serve_one(listener, second, mode, 2) != 0)
      status = 1;
  } else {
    if (serve_one(listener, capture_path, mode, 1) != 0)
      status = 1;
  }

  close(listener);
  return status == 0 ? 0 : 1;
}
