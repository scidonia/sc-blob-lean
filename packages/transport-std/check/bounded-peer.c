/*
 * The package-local scripted loopback peer for the bounded buffered-body case.
 *
 * It binds 127.0.0.1 on an ephemeral port, prints `PORT <n>`, reads the request head, serves one
 * `200 OK` whose `Content-Length` announces five octets and whose body is `hello`, then exits. It
 * never reaches a name resolver or the public network.
 *
 * Usage: bounded
 */

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define HEAD_CAP 65536u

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

/* Read up to and including the request head's terminating CRLFCRLF. */
static int read_head(int fd) {
  unsigned char buffer[HEAD_CAP];
  size_t used = 0;
  while (used < sizeof buffer) {
    ssize_t received = recv(fd, buffer + used, sizeof buffer - used, 0);
    if (received <= 0)
      return -1;
    used += (size_t)received;
    for (size_t i = 3; i < used; i++) {
      if (buffer[i - 3] == '\r' && buffer[i - 2] == '\n' &&
          buffer[i - 1] == '\r' && buffer[i] == '\n')
        return 0;
    }
  }
  return -1;
}

int main(int argc, char **argv) {
  if (argc != 2 || strcmp(argv[1], "bounded") != 0) {
    fprintf(stderr, "usage: bounded-peer bounded\n");
    return 2;
  }
  signal(SIGPIPE, SIG_IGN);

  int listener = socket(AF_INET, SOCK_STREAM, 0);
  if (listener < 0) {
    perror("bounded-peer: socket");
    return 1;
  }
  int reuse = 1;
  if (setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) != 0) {
    perror("bounded-peer: setsockopt");
    return 1;
  }
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) {
    perror("bounded-peer: bind");
    return 1;
  }
  socklen_t address_length = sizeof address;
  if (getsockname(listener, (struct sockaddr *)&address, &address_length) != 0) {
    perror("bounded-peer: getsockname");
    return 1;
  }
  if (listen(listener, 1) != 0) {
    perror("bounded-peer: listen");
    return 1;
  }
  printf("PORT %u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);

  int client = accept(listener, NULL, NULL);
  if (client < 0) {
    perror("bounded-peer: accept");
    return 1;
  }
  close(listener);

  if (read_head(client) != 0) {
    fprintf(stderr, "bounded-peer: no complete request head\n");
    close(client);
    return 1;
  }
  static const char response[] = "HTTP/1.1 200 OK\r\n"
                                 "Content-Type: text/plain\r\n"
                                 "Content-Length: 5\r\n"
                                 "\r\n"
                                 "hello";
  int status = send_all(client, response, sizeof response - 1);
  close(client);
  return status == 0 ? 0 : 1;
}
