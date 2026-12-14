// The GUI and CLI build only the read path. Writes are helper-only.
#include "smc.h"
#include <IOKit/IOKitLib.h>
#include <math.h>
#include <string.h>

static uint32_t fourcc(const char *key) {
    uint32_t value = 0;
    for (int i = 0; i < 4; i++) value = (value << 8) | (unsigned char)key[i];
    return value;
}

uint32_t mactpu_smc_open(void) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return 0;
    io_connect_t connection = 0;
    kern_return_t rc = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    return rc == KERN_SUCCESS ? connection : 0;
}

void mactpu_smc_close(uint32_t connection) {
    if (connection) IOServiceClose(connection);
}

static int call(uint32_t connection, const uint8_t in[80], uint8_t out[80]) {
    memset(out, 0, 80);
    size_t size = 80;
    return IOConnectCallStructMethod(connection, 2, in, 80, out, &size) == KERN_SUCCESS
        && size == 80 && out[40] == 0;
}

double mactpu_smc_read(uint32_t connection, const char *key) {
    if (!connection || !key || strlen(key) != 4) return NAN;
    uint8_t in[80] = {0}, out[80];
    const uint32_t id = fourcc(key);
    memcpy(in, &id, sizeof id);
    in[42] = 9;
    if (!call(connection, in, out)) return NAN;
    uint32_t length, type;
    memcpy(&length, out + 28, sizeof length);
    memcpy(&type, out + 32, sizeof type);
    if (length == 0 || length > 32) return NAN;
    memcpy(in + 28, &length, sizeof length);
    in[42] = 5;
    if (!call(connection, in, out)) return NAN;
    const uint8_t *p = out + 48;
    if (type == fourcc("flt ") && length == 4) {
        float value;
        memcpy(&value, p, sizeof value);
        return value;
    }
    if (type == fourcc("ui8 ") && length == 1) return p[0];
    if (length == 2) {
        const uint16_t v = ((uint16_t)p[0] << 8) | p[1];
        if (type == fourcc("fpe2")) return v / 4.0;
        if (type == fourcc("sp78")) return (int16_t)v / 256.0;
        if (type == fourcc("ui16")) return v;
    }
    return NAN;
}

#ifdef TURBO_HELPER
int turboWrite(uint32_t connection, const char *key, double value) {
    int target = !strcmp(key,"F0Tg") || !strcmp(key,"F1Tg");
    if (target) {
        const char *limit = key[1]=='0' ? "F0Mx" : "F1Mx";
        const char *floor = key[1]=='0' ? "F0Mn" : "F1Mn";
        if (!(value>0 && value<=15000 && value<=mactpu_smc_read(connection,limit) &&
              value>=mactpu_smc_read(connection,floor))) return 0;
    } else if ((strcmp(key,"Ftst") && strcmp(key,"F0Md") && strcmp(key,"F1Md")) ||
               (value!=0 && value!=1)) return 0;
    uint8_t in[80]={0}, out[80];
    uint32_t id=fourcc(key), size, type;
    memcpy(in,&id,4);
    in[42]=9;
    if (!call(connection,in,out)) return 0;
    memcpy(&size,out+28,4);
    memcpy(&type,out+32,4);
    if (target) {
        if (size!=4 || type!=fourcc("flt ")) return 0;
        float rpm=(float)value;
        memcpy(in+48,&rpm,4);
    } else {
        if (size!=1 || type!=fourcc("ui8 ")) return 0;
        in[48]=(uint8_t)value;
    }
    memcpy(in+28,&size,4);
    in[42]=6;
    return call(connection,in,out);
}
#endif
