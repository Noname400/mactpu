#pragma once

typedef struct {
    double (*read)(const char *);
    int (*write)(const char *, double);
    int (*alive)(void);
    void (*pauseMs)(unsigned);
} TurboIO;

int turboReady(const TurboIO *io);
int turboRecoverIdle(const TurboIO *io);
int turboStart(const TurboIO *io);
int turboConfirmed(const TurboIO *io);
int turboRestore(const TurboIO *io);
int turboRestorePending(const TurboIO *io);
int quietSafe(const TurboIO *io);
int fixedStart(const TurboIO *io, int rpm);
int fixedConfirmed(const TurboIO *io, int rpm);
