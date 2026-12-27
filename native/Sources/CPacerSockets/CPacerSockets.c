#include "CPacerSockets.h"
#include <signal.h>
#include <string.h>

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
typedef SOCKET Socket;
typedef int SocketCount;
#define INVALID_FD INVALID_SOCKET
static volatile LONG stopping;
static BOOL WINAPI console_event(DWORD event) {
    if (event != CTRL_C_EVENT && event != CTRL_BREAK_EVENT) return FALSE;
    InterlockedExchange(&stopping, 1);
    return TRUE;
}
bool pacer_stopping(void) { return InterlockedCompareExchange(&stopping, 0, 0) != 0; }
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <poll.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <termios.h>
#include <unistd.h>
typedef int Socket;
typedef size_t SocketCount;
#define INVALID_FD (-1)
static atomic_bool stopping;
static void handle_signal(int number) {
    (void)number;
    atomic_store_explicit(&stopping, true, memory_order_relaxed);
}
bool pacer_stopping(void) { return atomic_load_explicit(&stopping, memory_order_relaxed); }
#endif

// Signals end the entire process, including an idle management shell.
// They stay installed across listener stops and restarts.
void pacer_install_signals(void) {
#ifdef _WIN32
    SetConsoleCtrlHandler(console_event, TRUE);
#else
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, handle_signal);
    signal(SIGINT, handle_signal);
#endif
}

#ifdef _WIN32
static DWORD original_mode;
bool pacer_console_interactive(void) {
    DWORD mode;
    return GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode) != 0;
}
bool pacer_console_hide_input(void) {
    HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
    return GetConsoleMode(input, &original_mode) &&
           SetConsoleMode(input, original_mode & ~(DWORD)ENABLE_ECHO_INPUT);
}
void pacer_console_restore_input(void) {
    SetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), original_mode);
}
#else
static struct termios original_mode;
bool pacer_console_interactive(void) { return isatty(STDIN_FILENO) != 0; }
bool pacer_console_hide_input(void) {
    if (tcgetattr(STDIN_FILENO, &original_mode) < 0) return false;
    struct termios mode = original_mode;
    mode.c_lflag &= ~(tcflag_t)(ECHO | ECHONL);
    return tcsetattr(STDIN_FILENO, TCSANOW, &mode) == 0;
}
void pacer_console_restore_input(void) {
    tcsetattr(STDIN_FILENO, TCSANOW, &original_mode);
}
#endif

void pacer_shutdown(uintptr_t fd) {
#ifdef _WIN32
    shutdown(fd, SD_BOTH);
#else
    shutdown((Socket)fd, SHUT_RDWR);
#endif
}

void pacer_close(uintptr_t fd) {
#ifdef _WIN32
    closesocket(fd);
#else
    close((Socket)fd);
#endif
}

void pacer_cleanup(void) {
#ifdef _WIN32
    WSACleanup();
#endif
}

static bool nonblocking(Socket fd) {
#ifdef _WIN32
    u_long enabled = 1;
    return ioctlsocket(fd, FIONBIO, &enabled) == 0;
#else
    return fcntl(fd, F_SETFL, O_NONBLOCK) == 0;
#endif
}

bool pacer_listen(const char *host, uint16_t *port, uintptr_t *listener) {
#ifdef _WIN32
    WSADATA data;
    if (WSAStartup(MAKEWORD(2, 2), &data) != 0) return false;
    int size = sizeof(struct sockaddr_in);
#else
    socklen_t size = sizeof(struct sockaddr_in);
#endif
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
#ifdef __APPLE__
    address.sin_len = sizeof(address);
#endif
    address.sin_port = htons(*port);
    if (strcmp(host, "localhost") == 0) host = "127.0.0.1";
    // A failed conversion leaves a zero address, which would bind all interfaces.
    if (inet_pton(AF_INET, host, &address.sin_addr) != 1) {
        pacer_cleanup();
        return false;
    }

    Socket fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd == INVALID_FD) {
        pacer_cleanup();
        return false;
    }
#ifndef _WIN32
    int reuse = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
#endif
    if (!nonblocking(fd) || bind(fd, (struct sockaddr *)&address, size) != 0 ||
        listen(fd, 64) != 0 || getsockname(fd, (struct sockaddr *)&address, &size) != 0) {
        pacer_close((uintptr_t)fd);
        pacer_cleanup();
        return false;
    }
    *port = ntohs(address.sin_port);
    *listener = (uintptr_t)fd;
    return true;
}

// Poll also wakes for errors and hangups. The following nonblocking operation
// reports them without ever extending the caller's deadline.
static int wait_ready(Socket fd, bool writing, int timeout_ms) {
#ifdef _WIN32
    WSAPOLLFD item = {fd, (short)(writing ? POLLWRNORM : POLLRDNORM), 0};
    return WSAPoll(&item, 1, timeout_ms);
#else
    struct pollfd item = {fd, (short)(writing ? POLLOUT : POLLIN), 0};
    return poll(&item, 1, timeout_ms);
#endif
}

int pacer_accept(uintptr_t listener, uintptr_t *client) {
    int ready = wait_ready((Socket)listener, false, 250);
    if (ready <= 0) return ready;
    Socket fd = accept((Socket)listener, NULL, NULL);
    if (fd == INVALID_FD) return -1;
    if (!nonblocking(fd)) {
        pacer_close((uintptr_t)fd);
        return -1;
    }
    *client = (uintptr_t)fd;
    return 1;
}

int pacer_receive(uintptr_t fd, void *buffer, int count, int timeout_ms) {
    if (count <= 0 || wait_ready((Socket)fd, false, timeout_ms) <= 0) return -1;
    return (int)recv((Socket)fd, buffer, (SocketCount)count, 0);
}

int pacer_send(uintptr_t fd, const void *buffer, int count, int timeout_ms) {
    if (count <= 0 || wait_ready((Socket)fd, true, timeout_ms) <= 0) return -1;
    return (int)send((Socket)fd, buffer, (SocketCount)count, 0);
}

bool pacer_stream_ended(uintptr_t fd) {
    // No further client bytes are valid after a bodyless SSE request.
    return wait_ready((Socket)fd, false, 0) != 0;
}
