#include <libssh2.h>
#include <libssh2_sftp.h>

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static inline int openborld_sftp_connect(const char *host, const char *port)
{
    struct addrinfo hints = {0};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_NUMERICSERV;
    struct addrinfo *addresses = NULL;
    if (getaddrinfo(host, port, &hints, &addresses) != 0)
        return -1;

    int connected = -1;
    for (struct addrinfo *address = addresses; address; address = address->ai_next) {
        int fd = socket(address->ai_family, address->ai_socktype, address->ai_protocol);
        if (fd < 0)
            continue;

        fcntl(fd, F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
        int enabled = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
#endif

        int flags = fcntl(fd, F_GETFL);
        if (flags != -1 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1) {
            int result = connect(fd, address->ai_addr, address->ai_addrlen);
            if (result < 0 && errno == EINPROGRESS) {
                struct pollfd pending = { .fd = fd, .events = POLLOUT };
                int error = 0;
                socklen_t length = sizeof(error);
                if (poll(&pending, 1, 5000) > 0 &&
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0)
                    result = 0;
            }
            if (result == 0 && fcntl(fd, F_SETFL, flags) != -1) {
                connected = fd;
                break;
            }
        }
        close(fd);
    }
    freeaddrinfo(addresses);
    return connected;
}

static inline int openborld_sftp_posix_rename(LIBSSH2_SFTP *sftp, const char *source, const char *target)
{
#if LIBSSH2_VERSION_NUM >= 0x010B01
    return libssh2_sftp_posix_rename_ex(sftp, source, strlen(source), target, strlen(target));
#else
    return LIBSSH2_ERROR_METHOD_NOT_SUPPORTED;
#endif
}
