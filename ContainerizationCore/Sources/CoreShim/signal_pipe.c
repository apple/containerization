/*
 * Copyright © 2026 Apple Inc. and the Containerization project authors.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *   https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#if defined(__linux__) || defined(__APPLE__)

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

#include "signal_pipe.h"

static int signal_read_fd = -1;
static int signal_write_fd = -1;
static cz_signal_deliver_fn signal_deliver = NULL;

// Async-signal-safe: one write(2) to a non-blocking pipe. A full pipe drops the signal.
static void signal_handler(int signo) {
  int saved_errno = errno;
  unsigned char byte = (unsigned char)signo;
  (void)write(signal_write_fd, &byte, 1);
  errno = saved_errno;
}

static void *signal_reader(void *arg) {
  (void)arg;
  // Lets process-directed signals reach this thread when every other thread blocks them.
  sigset_t all;
  sigfillset(&all);
  pthread_sigmask(SIG_UNBLOCK, &all, NULL);
  for (;;) {
    unsigned char byte;
    ssize_t n = read(signal_read_fd, &byte, 1);
    if (n == 1) {
      signal_deliver((int)byte);
      continue;
    }
    if (n < 0 && errno == EINTR) {
      continue;
    }
    return NULL;
  }
}

static int set_cloexec(int fd) {
  if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
    return -1;
  }
  return 0;
}

static void close_pair(int fds[2]) {
  int saved_errno = errno;
  close(fds[0]);
  close(fds[1]);
  errno = saved_errno;
}

int cz_signal_start(cz_signal_deliver_fn deliver) {
  int fds[2];
  if (pipe(fds) < 0) {
    return -1;
  }
  if (set_cloexec(fds[0]) < 0 || set_cloexec(fds[1]) < 0 ||
      fcntl(fds[1], F_SETFL, O_NONBLOCK) < 0) {
    close_pair(fds);
    return -1;
  }
  signal_read_fd = fds[0];
  signal_write_fd = fds[1];
  signal_deliver = deliver;

  pthread_t thread;
  int rc = pthread_create(&thread, NULL, signal_reader, NULL);
  if (rc != 0) {
    signal_read_fd = -1;
    signal_write_fd = -1;
    close_pair(fds);
    errno = rc;
    return -1;
  }
  pthread_detach(thread);
  return 0;
}

int cz_signal_catch(int signo) {
  struct sigaction action;
  memset(&action, 0, sizeof(action));
  action.sa_handler = signal_handler;
  action.sa_flags = SA_RESTART;
  sigemptyset(&action.sa_mask);
  return sigaction(signo, &action, NULL);
}

int cz_signal_ignore(int signo) {
  struct sigaction action;
  memset(&action, 0, sizeof(action));
  action.sa_handler = SIG_IGN;
  sigemptyset(&action.sa_mask);
  return sigaction(signo, &action, NULL);
}

#endif
