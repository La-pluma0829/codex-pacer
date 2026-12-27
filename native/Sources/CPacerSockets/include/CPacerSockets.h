#ifndef PACER_SOCKETS_H
#define PACER_SOCKETS_H

#include <stdbool.h>
#include <stdint.h>

// uintptr_t holds both POSIX file descriptors and pointer-sized Winsock handles.
bool pacer_listen(const char *host, uint16_t *port, uintptr_t *listener);
void pacer_install_signals(void);
bool pacer_stopping(void);
void pacer_cleanup(void);
void pacer_shutdown(uintptr_t fd);
void pacer_close(uintptr_t fd);

// Accept returns 1 for a client, 0 on timeout or interruption, -1 on failure.
int pacer_accept(uintptr_t listener, uintptr_t *client);
int pacer_receive(uintptr_t fd, void *buffer, int count, int timeout_ms);
int pacer_send(uintptr_t fd, const void *buffer, int count, int timeout_ms);
bool pacer_stream_ended(uintptr_t fd);

// The management shell is the sole owner of console input.
bool pacer_console_interactive(void);
bool pacer_console_hide_input(void);
void pacer_console_restore_input(void);

#endif
