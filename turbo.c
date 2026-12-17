#include "turbo.h"
#include <math.h>

// The only candidate hardware configuration has exactly two fans.
static const char *const modes[] = {"F0Md", "F1Md"};
static const char *const limits[] = {"F0Mx", "F1Mx"};
static const char *const floors[] = {"F0Mn", "F1Mn"};
static const char *const speeds[] = {"F0Ac", "F1Ac"};
static const char *const targets[] = {"F0Tg", "F1Tg"};
enum { WRITE_TICKS=50, STABLE_READS=12 };

int turboReady(const TurboIO *io) {
    if (io->read("FNum") != 2 || io->read("Ftst") != 0) return 0;
    for (int i=0; i<2; i++) {
        double low=io->read(floors[i]), high=io->read(limits[i]);
        double rpm=io->read(speeds[i]), requested=io->read(targets[i]);
        if (io->read(modes[i]) != 0 || !(low>0 && low<high && high<=15000 &&
            rpm>=0 && rpm<=1.05*high && requested>=0 && requested<=high)) return 0;
    }
    return 1;
}

static int set(const TurboIO *io, const char *key, double value, int attempts, int *pending) {
    // Accepted writes can appear later. Do not reissue an accepted request.
    for (int n=0; n<attempts && io->alive(); n++) {
        if (!*pending) *pending=io->write(key,value);
        if (*pending && io->read(key)==value) { *pending=0; return 1; }
        io->pauseMs(100);
    }
    return 0;
}

int turboRecoverIdle(const TurboIO *io) {
    int stable=0;
    for (int n=0; n<100; ++n) {
        if (io->read("FNum")!=2 || io->read(modes[0])!=0 || io->read(modes[1])!=0) return 0;
        double flag=io->read("Ftst");
        if (flag==0) {
            if (++stable==10) return 1;
        } else if (flag==1) {
            stable=0;
            io->write("Ftst",0);
        } else return 0;
        io->pauseMs(100);
    }
    return 0;
}

static int restore(const TurboIO *io, int watch) {
    // Reset immediately. An accepted, unobserved write can still arrive
    // during the entire start window; earlier zeros alone are not proof.
    int stable=0;
    for (int attempt=0; attempt<WRITE_TICKS+STABLE_READS; attempt++) {
        int changed=0;
        for (int i=0; i<2; i++) {
            if (io->read(modes[i])==1) { io->write(modes[i],0); changed=1; }
        }
        if (io->read("Ftst")==1) { io->write("Ftst",0); changed=1; }
        if (changed) stable=0;
        if (io->read("Ftst")==0 && io->read(modes[0])==0 && io->read(modes[1])==0) {
            if (attempt>=watch && ++stable>=STABLE_READS) return 1;
        } else stable=0;
        io->pauseMs(100);
    }
    return 0;
}

int turboRestore(const TurboIO *io) { return restore(io,0); }
int turboRestorePending(const TurboIO *io) { return restore(io,WRITE_TICKS); }

// Mac16,5: Tp readings intermittently drop to 0–2 together. Never use
// those samples as temperatures. Te and GPU must remain valid throughout.
int quietSafe(const TurboIO *io) {
    static unsigned incomplete;
    int low=0;
    static const char *const sensors[]={"Tp01","Tp05","Tp09","Tp0D","Tp0Y","Tp0b","Tp0e",
        "Te05","Te0S","Tg1U","Tg1k","Tg0K","Tg0L","Tg0d","Tg0e","Tg0j","Tg0k"};
    for (unsigned i=0; i<sizeof sensors/sizeof sensors[0]; i++) {
        double t=io->read(sensors[i]);
        if (sensors[i][1]=='p' && t>=0 && t<=2) { low=1; continue; }
        if (!(t>=5 && t<75)) return 0;
    }
    // The helper samples every 250 ms. Bound the grace period even at idle.
    if (!low) incomplete=0;
    return !low || ++incomplete<20;
}

static int startFans(const TurboIO *io,int fixed) {
    if (!turboReady(io) || !io->alive()) return 0;
    double max[2]={io->read(limits[0]),io->read(limits[1])};
    if (!(max[0]>0 && max[0]<=15000 && max[1]>0 && max[1]<=15000)) return 0;
    if (fixed) {
        if (!quietSafe(io)) return 0;
        for (int i=0; i<2; i++) {
            if (!(fixed>=io->read(floors[i]) && fixed<=max[i] && fixed>=io->read(targets[i]))) return 0;
        }
    }
    int pending=0;
    if (!set(io,"Ftst",1,WRITE_TICKS,&pending)) goto fail;
    for (int n=0; n<30; n++) {
        if (!io->alive()) goto fail;
        io->pauseMs(100);
    }
    for (int i=0; i<2; i++) {
        if (!io->alive() || io->read("Ftst")!=1 || io->read(limits[i])!=max[i] ||
            (fixed && (!quietSafe(io) || !(io->read(targets[i])<=fixed))) ||
            !set(io,modes[i],1,WRITE_TICKS,&pending) || !set(io,targets[i],fixed?fixed:max[i],10,&pending)) goto fail;
    }
    return 1;
fail:
    if (pending) turboRestorePending(io); else turboRestore(io);
    return 0;
}

int turboStart(const TurboIO *io) { return startFans(io,0); }
int fixedStart(const TurboIO *io,int rpm) { return rpm>0 && startFans(io,rpm); }

static int confirmed(const TurboIO *io,int fixed) {
    if (io->read("Ftst")!=1 || io->read("FNum")!=2) return 0;
    for (int i=0; i<2; i++) {
        double max=io->read(limits[i]), actual=io->read(speeds[i]);
        double target=fixed?fixed:max;
        if (io->read(modes[i])!=1 || io->read(targets[i])!=target ||
            !(target>0 && target<=max && max<=15000 && actual>=0.95*target && actual<=1.05*target)) return 0;
    }
    return 1;
}

int turboConfirmed(const TurboIO *io) { return confirmed(io,0); }
int fixedConfirmed(const TurboIO *io,int rpm) { return rpm>0 && confirmed(io,rpm); }
