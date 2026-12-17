#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <fcntl.h>
#include <errno.h>
#include "smc.h"
#include "peer.h"
#include <poll.h>
#include <string.h>

int controlOpen(int mode) {
    struct sockaddr_un addr={.sun_family=AF_UNIX,.sun_path="/var/run/mactpu.sock"};
    int fd=socket(AF_UNIX,SOCK_STREAM,0), yes=1;
    if (fd<0) return -1;
    uid_t uid; gid_t gid;
    if (fcntl(fd,F_SETFD,FD_CLOEXEC) || fcntl(fd,F_SETFL,O_NONBLOCK) ||
        setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&yes,sizeof yes) ||
        connect(fd,(void *)&addr,sizeof addr) || getpeereid(fd,&uid,&gid) || uid!=0) {
        close(fd); return -1;
    }
    if (!trustedPeer(fd,MACTPU_SERVICE)) { close(fd); return -2; }
    int request=mode ? mode : MACTPU_CHECK_RECOVERY;
    if (send(fd,&request,sizeof request,0)!=sizeof request) { close(fd); return -1; }
    if (!mode) {
        struct pollfd p={fd,POLLIN,0};
        char reply[4];
        int ok=poll(&p,1,400)>0 && recv(fd,reply,sizeof reply,0)==sizeof reply &&
               !memcmp(reply,MACTPU_HELLO,sizeof reply);
        close(fd); return ok ? 0 : -2;
    }
    return fd;
}
int controlPulse(int fd) {
    char byte=1;
    return recv(fd,&byte,1,MSG_PEEK|MSG_DONTWAIT)<0 && errno==EAGAIN && send(fd,&byte,1,0)==1;
}
