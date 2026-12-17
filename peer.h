#pragma once
// Identity checks are in addition to the socket's UID and console checks.
int trustedPeer(int fd, const char *expectedID);
#define MACTPU_HELLO "MTP3"
// Read-only capability check. Older daemons reject this without a session.
#define MACTPU_CHECK_RECOVERY (-2)
#define MACTPU_CLIENT "local.mactpu.monitor"
#define MACTPU_SERVICE "local.mactpu.turbo"
