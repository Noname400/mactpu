// Local-only test: never contacts the installed daemon or opens SMC.
#include <assert.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#include "peer.h"

int main(void) {
    char dir[]=".build/peer.XXXXXX";
    assert(mkdtemp(dir));
    struct sockaddr_un addr={.sun_family=AF_UNIX};
    snprintf(addr.sun_path,sizeof addr.sun_path,"%s/check",dir);
    int server=socket(AF_UNIX,SOCK_STREAM,0);
    assert(server>=0 && !bind(server,(void *)&addr,sizeof addr) && !listen(server,1));
    int client=socket(AF_UNIX,SOCK_STREAM,0);
    assert(client>=0 && !connect(client,(void *)&addr,sizeof addr));
    int fd=accept(server,NULL,NULL);
    assert(fd>=0);
    int ok=trustedPeer(fd,"local.mactpu.peer-test") && trustedPeer(client,"local.mactpu.peer-test");
    int wrong=trustedPeer(fd,"local.mactpu.monitor") || trustedPeer(client,"local.mactpu.turbo");
    close(fd); close(client); close(server); unlink(addr.sun_path); rmdir(dir);
    printf("peer: own identity=%d, wrong identity=%d\n",ok,wrong);
    return ok && !wrong ? 0 : 1;
}
