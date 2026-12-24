/*
 * The scripted loopback S3-like peer for the LeanIn upload contract.
 *
 * It binds only 127.0.0.1 on an ephemeral port and prints `PORT <port>` on startup. Each
 * accepted connection serves one HTTP/1.1 request (`Connection: close`); request bodies are
 * streamed to `<artifact-dir>/request-<id>.body` and structured records are written to standard
 * output, one line per record:
 *
 *   REQUEST <id> <method> <path> <query|-> <x-amz-content-sha256|-> <content-length|->
 *   BODY <id> <capture-path>
 *   ETAG <id> <partNumber> <etag>
 *   MAX_CONCURRENT <running-maximum-open-upload-part-requests>
 *   UPLOAD_ID <id> <uploadId>
 *   ERROR <id> <code> <message>
 *   ABORT <uploadId>
 *   END <request-count>
 *
 * The script is the first argument (`up1`, `up2`, `up3`, `up4`, `up5`) and the artifact
 * directory is the second. A `REPORT` line on standard input makes the peer emit
 * `END <request-count>` after all records already produced, so a reader can drain the peer's
 * output without timing.
 *
 *   up1  single PUT: POST/DELETE and other routes are refused; PUT /bucket/key returns 200.
 *   up2  create returns upload-up2; part 1 returns 200 with ETag "etag-1"; part 2's first
 *        attempt returns 503 SlowDown (throttled) and its retry returns 200 with ETag
 *        "etag-2"; the first UploadPart response is held until a second UploadPart request
 *        with a different part number arrives (with a watchdog timeout used only to avoid a
 *        deadlock); completion returns 200; abort returns 204.
 *   up3  create returns upload-up3; part 1 returns 200 with ETag "etag-ok"; part 2 returns
 *        500 InternalError on every attempt; abort returns 204; completion returns 200.
 *   up4  PUT /bucket/key returns 200; any other request is refused with 400.
 *   up5  create returns upload-up5; both UploadPart responses pass through the concurrency
 *        gate (held until two distinct part numbers arrive, recording MAX_CONCURRENT) and
 *        return 200 with ETags "etag-1" and "etag-2"; completion returns 200; abort returns
 *        204; any other request is refused with 400.
 */

#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define HEAD_CAP 65536u
#define READ_CHUNK 65536u

static const char *g_script;
static const char *g_artifacts;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_gate = PTHREAD_COND_INITIALIZER;
static int g_next_id = 1;
static int g_total_requests = 0;

/* up2 concurrency gate state */
static int g_part_active = 0;
static int g_max_concurrent = 0;
static int g_parts_seen[3] = {0, 0, 0};
static int g_distinct_parts = 0;
static int g_part2_attempts = 0;

static void emit_locked(const char *format, ...) {
  va_list args;
  va_start(args, format);
  vfprintf(stdout, format, args);
  va_end(args);
  fflush(stdout);
}

static void emit(const char *format, ...) {
  pthread_mutex_lock(&g_lock);
  va_list args;
  va_start(args, format);
  vfprintf(stdout, format, args);
  va_end(args);
  fflush(stdout);
  pthread_mutex_unlock(&g_lock);
}

static int send_all(int fd, const void *data, size_t length) {
  const unsigned char *bytes = (const unsigned char *)data;
  while (length > 0) {
    ssize_t sent = send(fd, bytes, length, MSG_NOSIGNAL);
    if (sent < 0) {
      if (errno == EINTR)
        continue;
      return -1;
    }
    if (sent == 0)
      return -1;
    bytes += (size_t)sent;
    length -= (size_t)sent;
  }
  return 0;
}

static int send_response(int fd, int status, const char *reason,
                         const char *content_type, const char *etag,
                         const char *body) {
  size_t body_len = body == NULL ? 0 : strlen(body);
  char head[1024];
  int written = snprintf(head, sizeof head,
    "HTTP/1.1 %d %s\r\n"
    "Content-Length: %zu\r\n"
    "%s%s%s"
    "%s%s%s"
    "Connection: close\r\n"
    "\r\n",
    status, reason, body_len,
    content_type == NULL ? "" : "Content-Type: ",
    content_type == NULL ? "" : content_type,
    content_type == NULL ? "" : "\r\n",
    etag == NULL ? "" : "ETag: ",
    etag == NULL ? "" : etag,
    etag == NULL ? "" : "\r\n");
  if (written < 0 || (size_t)written >= sizeof head)
    return -1;
  if (send_all(fd, head, (size_t)written) != 0)
    return -1;
  if (body_len > 0 && send_all(fd, body, body_len) != 0)
    return -1;
  return 0;
}

static int send_no_content(int fd) {
  static const char response[] =
    "HTTP/1.1 204 No Content\r\n"
    "Connection: close\r\n"
    "\r\n";
  return send_all(fd, response, sizeof response - 1);
}

static void respond_error(int fd, int id, int status, const char *reason,
                          const char *code, const char *message) {
  char document[512];
  snprintf(document, sizeof document,
    "<Error><Code>%s</Code><Message>%s</Message></Error>", code, message);
  emit("ERROR %d %s %s\n", id, code, message);
  send_response(fd, status, reason, "application/xml", NULL, document);
}

static void respond_create(int fd, int id, const char *upload_id) {
  char document[512];
  snprintf(document, sizeof document,
    "<InitiateMultipartUploadResult><Bucket>bucket</Bucket><Key>key</Key>"
    "<UploadId>%s</UploadId></InitiateMultipartUploadResult>",
    upload_id);
  emit("UPLOAD_ID %d %s\n", id, upload_id);
  send_response(fd, 200, "OK", "application/xml", NULL, document);
}

/* Find a header value in the header block (starting after the request line) by
   case-insensitive name. */
static int find_header(const char *block, const char *name, char *out, size_t cap) {
  size_t name_len = strlen(name);
  const char *line = block;
  while (*line != '\0') {
    const char *end = strstr(line, "\r\n");
    if (end == NULL || end == line)
      break;
    const char *colon = memchr(line, ':', (size_t)(end - line));
    if (colon != NULL) {
      size_t key_len = (size_t)(colon - line);
      while (key_len > 0 && (line[key_len - 1] == ' ' || line[key_len - 1] == '\t'))
        key_len--;
      if (key_len == name_len && strncasecmp(line, name, name_len) == 0) {
        const char *value = colon + 1;
        while (value < end && (*value == ' ' || *value == '\t'))
          value++;
        size_t value_len = (size_t)(end - value);
        if (value_len >= cap)
          value_len = cap - 1;
        memcpy(out, value, value_len);
        out[value_len] = '\0';
        return 1;
      }
    }
    line = end + 2;
  }
  return 0;
}

/* Find a query parameter (bare or `name=value`) and copy its value. */
static int query_param_value(const char *query, const char *name, char *out, size_t cap) {
  size_t name_len = strlen(name);
  const char *cursor = query;
  while (cursor != NULL && *cursor != '\0') {
    const char *amp = strchr(cursor, '&');
    const char *end = amp == NULL ? cursor + strlen(cursor) : amp;
    const char *eq = memchr(cursor, '=', (size_t)(end - cursor));
    const char *key_end = eq == NULL ? end : eq;
    if ((size_t)(key_end - cursor) == name_len &&
        strncmp(cursor, name, name_len) == 0) {
      const char *value = eq == NULL ? end : eq + 1;
      size_t value_len = (size_t)(end - value);
      if (value_len >= cap)
        value_len = cap - 1;
      memcpy(out, value, value_len);
      out[value_len] = '\0';
      return 1;
    }
    if (amp == NULL)
      break;
    cursor = amp + 1;
  }
  return 0;
}

/* Read the declared request body, writing it to the artifact file for `id`. */
static int capture_body(int fd, const unsigned char *head, size_t head_length,
                        size_t have, long declared, int id, char *path_out,
                        size_t path_cap) {
  if (declared < 0)
    declared = 0;
  int written = snprintf(path_out, path_cap, "%s/request-%d.body", g_artifacts, id);
  if (written < 0 || (size_t)written >= path_cap)
    return -1;
  FILE *out = fopen(path_out, "wb");
  if (out == NULL)
    return -1;
  size_t extra = have > head_length ? have - head_length : 0;
  if (extra > (size_t)declared)
    extra = (size_t)declared;
  if (extra > 0 && fwrite(head + head_length, 1, extra, out) != extra) {
    fclose(out);
    return -1;
  }
  size_t received = extra;
  unsigned char chunk[READ_CHUNK];
  while (received < (size_t)declared) {
    size_t want = (size_t)declared - received;
    if (want > sizeof chunk)
      want = sizeof chunk;
    ssize_t got = recv(fd, chunk, want, 0);
    if (got < 0) {
      if (errno == EINTR)
        continue;
      fclose(out);
      return -1;
    }
    if (got == 0) {
      fclose(out);
      return -1;
    }
    if (fwrite(chunk, 1, (size_t)got, out) != (size_t)got) {
      fclose(out);
      return -1;
    }
    received += (size_t)got;
  }
  return fclose(out) == 0 ? 0 : -1;
}

/* Hold an UploadPart response until a second distinct part request has arrived, updating the
   running maximum of concurrently open UploadPart requests. The timeout is a deadlock watchdog
   only; it never contributes to an assertion. */
static void gate_part(int id, int part_number) {
  struct timespec deadline;
  clock_gettime(CLOCK_REALTIME, &deadline);
  deadline.tv_sec += 10;
  (void)id;
  pthread_mutex_lock(&g_lock);
  g_part_active++;
  if (g_part_active > g_max_concurrent)
    g_max_concurrent = g_part_active;
  if (part_number >= 1 && part_number <= 2 && !g_parts_seen[part_number]) {
    g_parts_seen[part_number] = 1;
    g_distinct_parts++;
  }
  emit_locked("MAX_CONCURRENT %d\n", g_max_concurrent);
  while (g_distinct_parts < 2) {
    int rc = pthread_cond_timedwait(&g_gate, &g_lock, &deadline);
    if (rc == ETIMEDOUT)
      break;
  }
  if (g_distinct_parts >= 2)
    pthread_cond_broadcast(&g_gate);
  pthread_mutex_unlock(&g_lock);
}

static void part_done(void) {
  pthread_mutex_lock(&g_lock);
  if (g_part_active > 0)
    g_part_active--;
  pthread_mutex_unlock(&g_lock);
}

static void handle_part_up2(int fd, int id, int part_number) {
  gate_part(id, part_number);
  if (part_number == 1) {
    emit("ETAG %d 1 \"etag-1\"\n", id);
    send_response(fd, 200, "OK", NULL, "\"etag-1\"", "");
  } else if (part_number == 2) {
    int attempt;
    pthread_mutex_lock(&g_lock);
    g_part2_attempts++;
    attempt = g_part2_attempts;
    pthread_mutex_unlock(&g_lock);
    if (attempt == 1) {
      respond_error(fd, id, 503, "Service Unavailable", "SlowDown", "slow down");
    } else {
      emit("ETAG %d 2 \"etag-2\"\n", id);
      send_response(fd, 200, "OK", NULL, "\"etag-2\"", "");
    }
  } else {
    respond_error(fd, id, 400, "Bad Request", "InvalidArgument", "unexpected part");
  }
  part_done();
}

static void handle_part_up3(int fd, int id, int part_number) {
  if (part_number == 1) {
    emit("ETAG %d 1 \"etag-ok\"\n", id);
    send_response(fd, 200, "OK", NULL, "\"etag-ok\"", "");
  } else if (part_number == 2) {
    respond_error(fd, id, 500, "Internal Server Error", "InternalError", "internal failure");
  } else {
    respond_error(fd, id, 400, "Bad Request", "InvalidArgument", "unexpected part");
  }
}

static void handle_script(int fd, int id, const char *method, const char *path,
                          const char *query) {
  char value[512];
  int is_object = strcmp(path, "/bucket/key") == 0;
  if (strcmp(g_script, "up1") == 0) {
    if (is_object && strcmp(method, "PUT") == 0) {
      send_response(fd, 200, "OK", NULL, "\"etag-put\"", "");
    } else {
      respond_error(fd, id, 400, "Bad Request", "InvalidArgument", "unexpected request");
    }
    return;
  }
  if (strcmp(g_script, "up4") == 0) {
    if (is_object && strcmp(method, "PUT") == 0 && query[0] == '\0') {
      send_response(fd, 200, "OK", NULL, "\"etag-put\"", "");
    } else {
      respond_error(fd, id, 400, "Bad Request", "InvalidArgument", "unexpected request");
    }
    return;
  }
  if (strcmp(g_script, "up2") == 0 || strcmp(g_script, "up3") == 0) {
    int is_up2 = strcmp(g_script, "up2") == 0;
    const char *upload_id = is_up2 ? "upload-up2" : "upload-up3";
    int has_uploads = query_param_value(query, "uploads", value, sizeof value);
    char part_number_text[32] = "";
    int has_part = query_param_value(query, "partNumber", part_number_text,
                                     sizeof part_number_text);
    char upload_value[256] = "";
    int has_upload_id = query_param_value(query, "uploadId", upload_value,
                                          sizeof upload_value);
    if (strcmp(method, "POST") == 0 && has_uploads && !has_upload_id) {
      respond_create(fd, id, upload_id);
    } else if (strcmp(method, "PUT") == 0 && is_object && has_part && has_upload_id) {
      int part_number = atoi(part_number_text);
      if (is_up2)
        handle_part_up2(fd, id, part_number);
      else
        handle_part_up3(fd, id, part_number);
    } else if (strcmp(method, "POST") == 0 && is_object && has_upload_id) {
      send_response(fd, 200, "OK", "application/xml", NULL,
        "<CompleteMultipartUploadResult><ETag>\"etag-final\"</ETag>"
        "</CompleteMultipartUploadResult>");
    } else if (strcmp(method, "DELETE") == 0 && is_object && has_upload_id) {
      emit("ABORT %s\n", upload_value);
      send_no_content(fd);
    } else {
      respond_error(fd, id, 400, "Bad Request", "InvalidArgument", "unexpected request");
    }
    return;
  }
  if (strcmp(g_script, "up5") == 0) {
    int has_uploads = query_param_value(query, "uploads", value, sizeof value);
    char part_number_text[32] = "";
    int has_part = query_param_value(query, "partNumber", part_number_text,
                                     sizeof part_number_text);
    char upload_value[256] = "";
    int has_upload_id = query_param_value(query, "uploadId", upload_value,
                                          sizeof upload_value);
    if (strcmp(method, "POST") == 0 && has_uploads && !has_upload_id) {
      respond_create(fd, id, "upload-up5");
    } else if (strcmp(method, "PUT") == 0 && is_object && has_part && has_upload_id) {
      int part_number = atoi(part_number_text);
      gate_part(id, part_number);
      if (part_number == 1) {
        emit("ETAG %d 1 \"etag-1\"\n", id);
        send_response(fd, 200, "OK", NULL, "\"etag-1\"", "");
      } else if (part_number == 2) {
        emit("ETAG %d 2 \"etag-2\"\n", id);
        send_response(fd, 200, "OK", NULL, "\"etag-2\"", "");
      } else {
        respond_error(fd, id, 400, "Bad Request", "InvalidArgument", "unexpected part");
      }
      part_done();
    } else if (strcmp(method, "POST") == 0 && is_object && has_upload_id) {
      send_response(fd, 200, "OK", "application/xml", NULL,
        "<CompleteMultipartUploadResult><ETag>\"etag-final\"</ETag>"
        "</CompleteMultipartUploadResult>");
    } else if (strcmp(method, "DELETE") == 0 && is_object && has_upload_id) {
      emit("ABORT %s\n", upload_value);
      send_no_content(fd);
    } else {
      respond_error(fd, id, 400, "Bad Request", "InvalidArgument", "unexpected request");
    }
    return;
  }
  respond_error(fd, id, 400, "Bad Request", "InvalidArgument", "unknown script");
}

static void *connection_thread(void *argument) {
  int fd = *(int *)argument;
  free(argument);
  unsigned char head[HEAD_CAP];
  size_t have = 0;
  size_t head_length = 0;
  int found = 0;
  while (!found && have < sizeof head) {
    ssize_t got = recv(fd, head + have, sizeof head - have, 0);
    if (got < 0) {
      if (errno == EINTR)
        continue;
      close(fd);
      return NULL;
    }
    if (got == 0) {
      close(fd);
      return NULL;
    }
    have += (size_t)got;
    for (size_t i = 3; i < have; i++) {
      if (head[i - 3] == '\r' && head[i - 2] == '\n' &&
          head[i - 1] == '\r' && head[i] == '\n') {
        head_length = i + 1;
        found = 1;
        break;
      }
    }
  }
  if (!found) {
    close(fd);
    return NULL;
  }
  char head_text[HEAD_CAP + 1];
  memcpy(head_text, head, head_length);
  head_text[head_length] = '\0';
  char *line_end = strstr(head_text, "\r\n");
  if (line_end == NULL) {
    close(fd);
    return NULL;
  }
  *line_end = '\0';
  char *first_space = strchr(head_text, ' ');
  if (first_space == NULL) {
    close(fd);
    return NULL;
  }
  *first_space = '\0';
  char *target = first_space + 1;
  char *second_space = strchr(target, ' ');
  if (second_space != NULL)
    *second_space = '\0';
  char method[32];
  char target_copy[2048];
  snprintf(method, sizeof method, "%s", head_text);
  snprintf(target_copy, sizeof target_copy, "%s", target);
  char path[1024];
  char query[1024];
  char *question = strchr(target_copy, '?');
  if (question != NULL) {
    *question = '\0';
    snprintf(path, sizeof path, "%s", target_copy);
    snprintf(query, sizeof query, "%s", question + 1);
  } else {
    snprintf(path, sizeof path, "%s", target_copy);
    query[0] = '\0';
  }
  char value[512];
  char sha[512] = "-";
  char content_length_text[64] = "-";
  long declared = 0;
  if (find_header(line_end + 2, "x-amz-content-sha256", value, sizeof value))
    snprintf(sha, sizeof sha, "%s", value);
  if (find_header(line_end + 2, "content-length", value, sizeof value)) {
    snprintf(content_length_text, sizeof content_length_text, "%s", value);
    errno = 0;
    char *stop = NULL;
    long parsed = strtol(value, &stop, 10);
    if (errno == 0 && stop != value && parsed >= 0)
      declared = parsed;
  }
  int id;
  pthread_mutex_lock(&g_lock);
  id = g_next_id++;
  g_total_requests++;
  pthread_mutex_unlock(&g_lock);
  emit("REQUEST %d %s %s %s %s %s\n", id, method, path,
       query[0] == '\0' ? "-" : query, sha, content_length_text);
  char body_path[2048];
  if (capture_body(fd, head, head_length, have, declared, id, body_path,
                   sizeof body_path) != 0) {
    close(fd);
    return NULL;
  }
  emit("BODY %d %s\n", id, body_path);
  handle_script(fd, id, method, path, query);
  close(fd);
  return NULL;
}

static void *stdin_thread(void *argument) {
  (void)argument;
  char line[256];
  while (fgets(line, sizeof line, stdin) != NULL) {
    if (strncmp(line, "REPORT", 6) == 0) {
      pthread_mutex_lock(&g_lock);
      emit_locked("END %d\n", g_total_requests);
      pthread_mutex_unlock(&g_lock);
    }
  }
  return NULL;
}

int main(int argc, char **argv) {
  if (argc != 3) {
    fprintf(stderr, "usage: peer <up1|up2|up3|up4|up5> <artifact-dir>\n");
    return 2;
  }
  g_script = argv[1];
  g_artifacts = argv[2];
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
  if (listen(listener, 16) != 0) {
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
  pthread_t reporter;
  if (pthread_create(&reporter, NULL, stdin_thread, NULL) == 0)
    pthread_detach(reporter);
  for (;;) {
    int client = accept(listener, NULL, NULL);
    if (client < 0) {
      if (errno == EINTR)
        continue;
      break;
    }
    int *slot = (int *)malloc(sizeof(int));
    if (slot == NULL) {
      close(client);
      continue;
    }
    *slot = client;
    pthread_t worker;
    if (pthread_create(&worker, NULL, connection_thread, slot) != 0) {
      close(client);
      free(slot);
      continue;
    }
    pthread_detach(worker);
  }
  close(listener);
  return 0;
}
