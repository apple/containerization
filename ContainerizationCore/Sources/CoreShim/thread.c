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
#include <pthread.h>
#include <stdlib.h>

#include "thread.h"

struct thread_start {
  cz_thread_fn fn;
  void *arg;
};

static void *thread_main(void *start_ptr) {
  struct thread_start start = *(struct thread_start *)start_ptr;
  free(start_ptr);
  start.fn(start.arg);
  return NULL;
}

int cz_thread_start(cz_thread_fn fn, void *arg) {
  struct thread_start *start = malloc(sizeof(*start));
  if (start == NULL) {
    errno = ENOMEM;
    return -1;
  }
  start->fn = fn;
  start->arg = arg;

  pthread_t thread;
  int rc = pthread_create(&thread, NULL, thread_main, start);
  if (rc != 0) {
    free(start);
    errno = rc;
    return -1;
  }
  pthread_detach(thread);
  return 0;
}

#endif
