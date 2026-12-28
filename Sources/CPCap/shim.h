#include <pcap/pcap.h>

#include <sys/select.h>
#include <errno.h>
static inline int ostWaitReadable(int fd) {
    if (fd<0 || fd>=FD_SETSIZE) {errno=EINVAL;return -1;}
    fd_set fds; FD_ZERO(&fds); FD_SET(fd,&fds);
    struct timeval timeout={0,1000};
    return select(fd+1,&fds,NULL,NULL,&timeout);
}
