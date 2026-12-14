#include <stdint.h>
int controlOpen(int mode);
int controlPulse(int fd);
uint32_t mactpu_smc_open(void);
void mactpu_smc_close(uint32_t connection);
double mactpu_smc_read(uint32_t connection, const char *key);
