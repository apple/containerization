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

#ifndef __SIGNAL_PIPE_H
#define __SIGNAL_PIPE_H

#if defined(__linux__) || defined(__APPLE__)

/// Called on the reader thread with each caught signal number.
typedef void (*cz_signal_deliver_fn)(int signo);

/// Creates the process-wide signal pipe and starts a detached thread that
/// reads it and calls `deliver` once per caught signal. Call once per process.
/// Returns 0, or -1 with errno set.
int cz_signal_start(cz_signal_deliver_fn deliver);

/// Installs a handler for `signo` that writes the signal number to the pipe.
/// Returns 0, or -1 with errno set.
int cz_signal_catch(int signo);

/// Sets the disposition of `signo` to SIG_IGN. Returns 0, or -1 with errno set.
int cz_signal_ignore(int signo);

#endif

#endif
