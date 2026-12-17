#include "smc.h"
#include "turbo.h"
#include "peer.h"
#include <spawn.h>
#include <sys/sysctl.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <signal.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <poll.h>

#define INSTALLED "/Library/PrivilegedHelperTools/local.mactpu.turbo"
int turboWrite(uint32_t, const char *, double);
static uint32_t smc;
static pid_t supervisor;
static int quietRPM;
static uint64_t heartbeat;
static uid_t owner;
static int consoleOwner(void) {
    struct stat st;
    return !stat("/dev/console",&st) && st.st_uid==owner;
}
static int connected(void) {
    if (getpid()!=supervisor) return 1;
    char buf[32];
    ssize_t n=recv(0,buf,sizeof buf,MSG_DONTWAIT);
    if (n==0 || (n<0 && errno!=EAGAIN && errno!=EINTR)) return 0;
    for (ssize_t i=0;i<n;i++) if (buf[i]!=1) return 0;
    uint64_t t=clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (t-heartbeat>7000000000ULL || !consoleOwner()) return 0;
    if (n>0) heartbeat=t;
    return 1;
}
static uint64_t deadline;
static volatile sig_atomic_t stop;
static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
static void interrupt(int sig) { (void)sig; stop=1; }
static int alive(void) { return !stop && (getpid()==supervisor || getppid()==supervisor) && now()<deadline; }
static double get(const char *key) { return mactpu_smc_read(smc,key); }
static int put(const char *key,double value) {
    if (key[2]=='T' && value!=(quietRPM ? quietRPM : 5777)) return 0;
    int ok=turboWrite(smc,key,value);
    return ok;
}
static void pauseMs(unsigned ms) {
    struct timespec delay={ms/1000,(long)(ms%1000)*1000000};
    while (nanosleep(&delay,&delay)<0 && errno==EINTR) {}
}
static const TurboIO io={get,put,alive,pauseMs};
static int matches(const char *key,const char *expected) {
    char buffer[128]; size_t size=sizeof buffer;
    return !sysctlbyname(key,buffer,&size,NULL,0) && size==strlen(expected)+1 && !memcmp(buffer,expected,size);
}
static int supported(void) {
    return matches("hw.model","Mac16,5") && matches("kern.osversion","26B131") &&
           get("F0Mx")==5777 && get("F1Mx")==5777;
}
enum { START_FAILED=7 };
static int run(int armed) {
    smc=mactpu_smc_open();
    if (!smc || !supported() || !turboReady(&io) || !alive()) return 2;
    if (write(armed,"A",1)!=1) return 2;
    close(armed);
    if (quietRPM ? !fixedStart(&io,quietRPM) : !turboStart(&io)) return START_FAILED;
    const int target=quietRPM ? quietRPM : 5777;
    int confirmed=0;
    const uint64_t ramp=now()+20000000000ULL;
    while (alive()) {
        if (get("Ftst")!=1 || get("F0Md")!=1 || get("F1Md")!=1 ||
            get("F0Tg")!=target || get("F1Tg")!=target) return 3;
        if (quietRPM && !quietSafe(&io)) return 6;
        if (quietRPM ? fixedConfirmed(&io,quietRPM) : turboConfirmed(&io)) {
            confirmed=1;
        }
        else if (confirmed || now()>ramp) return 4;
        pauseMs(250);
    }
    return confirmed ? 0 : 3;
}
static int serve(const char *uid) {
    int server=socket(AF_UNIX,SOCK_STREAM,0);
    struct sockaddr_un addr={.sun_family=AF_UNIX,.sun_path="/var/run/mactpu.sock"};
    umask(077);
    unlink(addr.sun_path);
    if (server<0 || bind(server,(void *)&addr,sizeof addr) || chmod(addr.sun_path,0600) ||
        chown(addr.sun_path,owner,0) || listen(server,8)) return 70;
    signal(SIGPIPE,SIG_IGN);
    pid_t worker=0;
    for (;;) {
        int fd=accept(server,NULL,NULL);
        if (fd<0) { if (errno==EINTR) continue; return 71; }
        uid_t user; gid_t group;
        struct pollfd p={fd,POLLIN,0};
        if (worker>0 && waitpid(worker,NULL,WNOHANG)==worker) worker=0;
        int mode=0;
        if (!getpeereid(fd,&user,&group) && user==owner && consoleOwner() &&
            poll(&p,1,500)>0 && recv(fd,&mode,sizeof mode,MSG_DONTWAIT)==sizeof mode &&
            trustedPeer(fd,MACTPU_CLIENT)) {
            if (mode==0 || mode==MACTPU_CHECK_RECOVERY) {
                // Handshake only: no worker, no SMC.
                send(fd,MACTPU_HELLO,4,MSG_DONTWAIT);
            } else if (!worker && (mode==120 || mode==300 || mode==-1 || (mode>=1350 && mode<=5777))) {
                char value[16]; snprintf(value,sizeof value,"%d",mode);
                char *args[]={INSTALLED,"--session-v3",(char *)uid,value,NULL};
                char *env[]={NULL};
                posix_spawn_file_actions_t actions;
                if (!posix_spawn_file_actions_init(&actions)) {
                    if (posix_spawn_file_actions_adddup2(&actions,fd,0) ||
                        posix_spawn_file_actions_addclose(&actions,fd) ||
                        posix_spawn_file_actions_addclose(&actions,server) ||
                        posix_spawn(&worker,INSTALLED,&actions,NULL,args,env)) worker=0;
                    posix_spawn_file_actions_destroy(&actions);
                }
            }
        }
        close(fd);
    }
}

int main(int argc,char **argv) {
    int duration=300;
    if (geteuid()==0 && ((argc==3 && !strcmp(argv[1],"--serve")) || (argc==4 && !strcmp(argv[1],"--session-v3")))) {
        char *end; long id=strtol(argv[2],&end,10);
        if (*end || id<501 || id>INT32_MAX) return 64;
        owner=(uid_t)id;
        if (argc==3) return serve(argv[2]);
        uid_t user; gid_t group;
        if (getpeereid(0,&user,&group) || user!=owner || !consoleOwner()) return 64;
        long mode=strtol(argv[3],&end,10);
        if (*end) return 64;
        if (mode==120 || mode==300 || mode==-1) duration=(int)mode;
        else if (mode>=1350 && mode<=5777) { quietRPM=(int)mode; duration=3600; }
        else return 64;
        heartbeat=now();
    }
    if (argc==2 && !strcmp(argv[1],"--supports-quiet")) return 0;
    if (argc==2 && !strcmp(argv[1],"--probe")) {
        smc=mactpu_smc_open();
        printf("candidate=%d automatic=%d maxima=%.0f/%.0f writes=0 Ftst=%.0f modes=%.0f/%.0f targets=%.0f/%.0f actual=%.0f/%.0f\n",supported(),turboReady(&io),get("F0Mx"),get("F1Mx"),get("Ftst"),get("F0Md"),get("F1Md"),get("F0Tg"),get("F1Tg"),get("F0Ac"),get("F1Ac"));
        mactpu_smc_close(smc); return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--protocol")) { puts(MACTPU_HELLO); return 0; }
    if (!heartbeat || geteuid()!=0) return 64;
    int lock=open(INSTALLED,O_RDONLY|O_NOFOLLOW);
    if (lock<0 || flock(lock,LOCK_EX|LOCK_NB)) return 65;
    signal(SIGTERM,interrupt); signal(SIGINT,interrupt); signal(SIGHUP,interrupt);
    deadline=duration<0 ? UINT64_MAX : now()+(uint64_t)duration*1000000000ULL;
    int fd[2]; if (pipe(fd)) return 66;
    // Fork before opening IOKit. Each process owns an independent connection.
    supervisor=getpid();
    pid_t child=fork();
    if (child<0) return 66;
    if (!child) {
        close(fd[0]); int result=run(fd[1]);
        // startFans already restores a partial start. The supervisor also
        // verifies every armed session, even if the worker exits abnormally.
        if (result!=2 && result!=START_FAILED && !turboRestore(&io)) result=5;
        _exit(result);
    }
    close(fd[1]);
    int status=0, grace=0;
    for (;;) {
        pid_t done=waitpid(child,&status,WNOHANG);
        if (done==child) break;
        if (done<0 && errno!=EINTR) return 67;
        // Allow a 250 ms poll, 5 s pending-write window and 12 stable reads.
        if (!connected()) stop=1;
        if (!alive()) {
            if (!grace) kill(child,SIGTERM);
            if (++grace>70) kill(child,SIGKILL);
        }
        pauseMs(100);
    }
    char flag; ssize_t n;
    do { n=read(fd[0],&flag,1); } while(n<0 && errno==EINTR);
    if (n==1) {
        smc=mactpu_smc_open();
        if (!smc) return 5;
        int restored=WIFEXITED(status) ? turboRestore(&io) : turboRestorePending(&io);
        mactpu_smc_close(smc);
        if (!restored) return 5;
    }
    return WIFEXITED(status)?WEXITSTATUS(status):3;
}
