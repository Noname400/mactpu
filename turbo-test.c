#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include "turbo.h"

static double mode[2], target[2], lock, count, speed[2];
static int writes, failSecond, stuck, cancel, delayed;
static int latch, busy, cancelDuringLatch, delayMode, modeTicks, elapsed;
static double temperature=55;
static double performance=55;
static double readKey(const char *key) {
    if (key[0]=='T' && key[1]=='p') return performance;
    if (key[0]=='T') return temperature;
    if (!strcmp(key,"FNum")) return count;
    if (!strcmp(key,"Ftst")) return lock;
    int i=key[1]-'0'; assert(i==0 || i==1);
    if (!strcmp(key+2,"Md")) return mode[i];
    if (!strcmp(key+2,"Tg")) return target[i];
    if (!strcmp(key+2,"Ac")) return speed[i];
    if (!strcmp(key+2,"Mn")) return 1300;
    if (!strcmp(key+2,"Mx")) return 5500+500*i;
    return NAN;
}
static int setKey(const char *key, double value) {
    writes++;
    if (!strcmp(key,"Ftst")) {
        if (delayed>0) { delayed--; return 0; }
        if (value==1 && latch>0) return 1;
        lock=value; return 1;
    }
    int i=key[1]-'0'; assert(i==0 || i==1);
    if (!strcmp(key+2,"Md")) {
        if (value && busy>0) { busy--; return 0; }
        if (value && i==1 && delayMode) { modeTicks=50; return 1; }
        if (!value && stuck) return 0;
        mode[i]=value; return 1;
    }
    assert(!strcmp(key+2,"Tg") && (value==5500+500*i || value==1800));
    if (i==1 && failSecond) return 0;
    target[i]=value; return 1;
}
static int alive(void) {return !cancel;}
static void pauseMs(unsigned ms) {
    elapsed+=ms;
    if (modeTicks>0) {
        cancel=1;
        if (--modeTicks==0) mode[1]=1;
    }
    if (latch>0) {
        if (cancelDuringLatch) cancel=1;
        if (--latch==0) lock=1;
    }
}
int main(void) {
    TurboIO io={readKey,setKey,alive,pauseMs};
    count=2; target[0]=target[1]=1500;
    lock=1; mode[1]=1; assert(!turboRecoverIdle(&io) && !writes);
    mode[1]=0; delayed=4; assert(turboRecoverIdle(&io) && lock==0 && writes==5);
    assert(turboRecoverIdle(&io) && writes==5);
    writes=0;
    assert(!fixedStart(&io,1400) && !writes);
    assert(!fixedStart(&io,5800) && !writes);
    temperature=80; assert(!fixedStart(&io,1800) && !writes);
    temperature=NAN; assert(!fixedStart(&io,1800) && !writes);
    temperature=55; performance=1.5; assert(quietSafe(&io));
    performance=0; assert(quietSafe(&io));
    for (int i=0;i<17;i++) assert(quietSafe(&io));
    assert(!quietSafe(&io));
    performance=55; assert(quietSafe(&io));
    performance=1.5; temperature=75; assert(!quietSafe(&io));
    temperature=55;
    performance=75; assert(!quietSafe(&io));
    performance=NAN; assert(!quietSafe(&io));
    performance=55; assert(fixedStart(&io,1800));
    assert(target[0]==1800 && target[1]==1800 && mode[0] && mode[1]);
    speed[0]=1790; speed[1]=1810; assert(fixedConfirmed(&io,1800));
    temperature=80; assert(!quietSafe(&io));
    assert(turboRestore(&io)); temperature=55;
    failSecond=1; target[0]=target[1]=1500;
    assert(!fixedStart(&io,1800) && !mode[0] && !mode[1] && !lock);
    failSecond=0;
    puts("Quiet: equal RPM, system floor, temperature, telemetry and rollback passed");
    assert(turboReady(&io));
    assert(turboStart(&io));
    assert(target[0]==5500 && target[1]==6000 && mode[0]==1 && mode[1]==1);
    assert(!turboConfirmed(&io)); speed[0]=5400; speed[1]=5800;
    assert(turboConfirmed(&io));
    assert(turboRestore(&io) && lock==0 && !mode[0] && !mode[1]);
    writes=0; count=0; assert(!turboStart(&io) && !writes);
    count=2; mode[1]=1; assert(!turboStart(&io) && !writes); mode[1]=0;
    speed[0]=NAN; assert(!turboStart(&io) && !writes); speed[0]=0;
    cancel=1; assert(!turboStart(&io) && !writes); cancel=0;
    failSecond=1; target[1]=1500; assert(!turboStart(&io));
    assert(!lock && !mode[0] && !mode[1]);
    failSecond=0; latch=4; busy=5;
    assert(turboStart(&io) && lock==1 && mode[0]==1 && mode[1]==1);
    assert(turboRestore(&io));
    latch=6; cancelDuringLatch=1;
    assert(!turboStart(&io));
    assert(latch==0 && !lock && !mode[0] && !mode[1]);
    for (int ticks=45; ticks<=50; ticks+=5) {
        cancel=0; latch=ticks;
        assert(!turboStart(&io));
        assert(latch==0 && !lock && !mode[0] && !mode[1]);
        assert(turboReady(&io));
    }
    cancelDuringLatch=0; cancel=0;
    delayMode=1;
    assert(!turboStart(&io) && modeTicks==0 && turboReady(&io));
    delayMode=0; cancel=0;
    // Supervisor cannot know whether a crashed worker left an accepted write.
    elapsed=0;
    assert(turboRestorePending(&io) && elapsed>=6100 && elapsed<7000);
    elapsed=0;
    assert(turboRestore(&io) && elapsed==1100);
    speed[0]=5550; speed[1]=6100;
    assert(turboReady(&io));
    speed[0]=5800; assert(!turboReady(&io));
    speed[0]=5400; speed[1]=5800;
    target[0]=5501; assert(!turboReady(&io)); target[0]=1500;
    assert(turboStart(&io)); stuck=1; assert(!turboRestore(&io));
    puts("Turbo: max per fan, RPM verification, veto, cancel and rollback passed");
}
