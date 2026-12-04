// probe — AV/C experiments against the HVR-M10 (throwaway hardware-probing tool).
//
//   probe status            one status snapshot (raw response bytes for each inquiry)
//   probe watch <seconds>   poll status every 250 ms, print a line whenever it changes
//   probe raw <hex bytes>   send an arbitrary AV/C frame, print the response
//   probe play|stop|rew|ff|pause   transport commands
//
// Build: see Makefile next to this file.

#include "AVCVideoServices.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <sys/time.h>
#include <unistd.h>

using namespace AVS;

static const UInt8 kTape = 0x20;  // tape recorder/player subunit 0

static double Now()
{
    struct timeval tv;
    gettimeofday(&tv, nullptr);
    return tv.tv_sec + tv.tv_usec / 1e6;
}

static void Log(char *) {}

static std::string Hex(const UInt8 *b, UInt32 n)
{
    std::string s;
    char t[4];
    for (UInt32 i = 0; i < n; i++) { snprintf(t, sizeof t, "%02X ", b[i]); s += t; }
    if (!s.empty()) s.pop_back();
    return s;
}

static const char *RespName(UInt8 r)
{
    switch (r)
    {
        case 0x08: return "NOT_IMPLEMENTED";
        case 0x09: return "ACCEPTED";
        case 0x0A: return "REJECTED";
        case 0x0B: return "IN_TRANSITION";
        case 0x0C: return "IMPLEMENTED/STABLE";
        case 0x0D: return "CHANGED";
        case 0x0F: return "INTERIM";
        default:   return "?";
    }
}

// Send a frame; returns "<resp name>: <hex>" or an IOReturn error string.
static std::string Send(AVCDevice *dev, const UInt8 *cmd, UInt32 len, bool terse = false)
{
    UInt8 resp[64] = {0};
    UInt32 rlen = sizeof resp;
    IOReturn r = dev->AVCCommand(cmd, len, resp, &rlen);
    char buf[64];
    if (r != kIOReturnSuccess)
    {
        snprintf(buf, sizeof buf, "IOReturn 0x%08X", r);
        return buf;
    }
    if (terse) return Hex(resp, rlen);
    return std::string(RespName(resp[0])) + ": " + Hex(resp, rlen);
}

struct Inquiry { const char *name; UInt8 cmd[8]; UInt32 len; };

static const Inquiry kInquiries[] = {
    { "transport",  { 0x01, kTape, 0xD0, 0x7F }, 4 },
    { "medium",     { 0x01, kTape, 0xDA, 0x7F, 0x7F }, 5 },
    { "timecode",   { 0x01, kTape, 0x51, 0x71, 0xFF, 0xFF, 0xFF, 0xFF }, 8 },
    { "relcounter", { 0x01, kTape, 0x57, 0x71, 0xFF, 0xFF, 0xFF, 0xFF }, 8 },
    { "outsignal",  { 0x01, kTape, 0x78, 0xFF }, 4 },
    { "insignal",   { 0x01, kTape, 0x79, 0xFF }, 4 },
    { "recdate",    { 0x01, kTape, 0x53, 0x71, 0xFF, 0xFF, 0xFF, 0xFF }, 8 },
    { "rectime",    { 0x01, kTape, 0x55, 0x71, 0xFF, 0xFF, 0xFF, 0xFF }, 8 },
    // unit-level: output plug signal format (FMT/FDF), plug 0
    { "oplugfmt",   { 0x01, 0xFF, 0x18, 0x00, 0xFF, 0xFF, 0xFF, 0xFF }, 8 },
};
static const int kNumInq = sizeof kInquiries / sizeof kInquiries[0];

static int Usage()
{
    fprintf(stderr, "usage: probe <step>...   steps: status watch:<sec> raw:<hex,..> play pause stop rew ff eject\n");
    return 64;
}

int main(int argc, char **argv)
{
    if (argc < 2) return Usage();
    setvbuf(stdout, nullptr, _IOLBF, 0);

    AVCDeviceController *controller = nullptr;
    StringLogger logger(Log);
    if (CreateAVCDeviceController(&controller, nullptr, nullptr) != kIOReturnSuccess || !controller)
    { fprintf(stderr, "no controller\n"); return 1; }
    for (int i = 0; i < 30 && CFArrayGetCount(controller->avcDeviceArray) == 0; i++) usleep(100000);
    usleep(400000);
    if (CFArrayGetCount(controller->avcDeviceArray) == 0) { fprintf(stderr, "no device\n"); return 2; }
    AVCDevice *dev = (AVCDevice *)CFArrayGetValueAtIndex(controller->avcDeviceArray, 0);
    dev->discoverAVCDeviceCapabilities();
    IOReturn orc = dev->openDevice(nullptr, nullptr);
    if (orc != kIOReturnSuccess) { fprintf(stderr, "open failed 0x%08X\n", orc); return 3; }

    // Steps run in order inside one process (the deck allows a single opener):
    //   status | watch:<sec> | raw:<hex,hex,...> | play | pause | stop | rew | ff | eject
    int rc = 0;
    double t0 = Now();
    std::string last[kNumInq];
    double lastCounter[kNumInq] = {0};
    for (int a = 1; a < argc && rc == 0; a++)
    {
        std::string step = argv[a];
        if (step == "status")
        {
            printf("device: %s  hasTape=%d isDV=%d isMPEG=%d dvMode=0x%02X mpegMode=0x%02X plugs=%u\n",
                   dev->deviceName, dev->hasTapeSubunit, dev->isDVDevice, dev->isMPEGDevice,
                   dev->dvMode, dev->mpegMode, (unsigned)dev->numOutputPlugs);
            for (int i = 0; i < kNumInq; i++)
                printf("%-11s %s\n", kInquiries[i].name,
                       Send(dev, kInquiries[i].cmd, kInquiries[i].len).c_str());
        }
        else if (step.compare(0, 6, "watch:") == 0)
        {
            double dur = atof(step.c_str() + 6), start = Now();
            while (Now() - start < dur)
            {
                for (int i = 0; i < kNumInq; i++)
                {
                    bool counter = !strcmp(kInquiries[i].name, "timecode");
                    std::string s = Send(dev, kInquiries[i].cmd, kInquiries[i].len);
                    if (s == last[i]) continue;
                    if (counter && Now() - lastCounter[i] < 2.0) continue;
                    printf("%7.2f %-11s %s\n", Now() - t0, kInquiries[i].name, s.c_str());
                    lastCounter[i] = Now(); last[i] = s;
                }
                usleep(200000);
            }
        }
        else if (step.compare(0, 4, "raw:") == 0)
        {
            UInt8 cmd[64]; UInt32 n = 0;
            const char *q = step.c_str() + 4;
            while (*q && n < sizeof cmd) { cmd[n++] = (UInt8)strtoul(q, (char **)&q, 16); if (*q == ',') q++; }
            printf("%7.2f raw %s -> %s\n", Now() - t0, step.c_str() + 4, Send(dev, cmd, n).c_str());
        }
        else
        {
            UInt8 op = 0, operand = 0;
            if      (step == "play")  { op = 0xC3; operand = 0x75; }
            else if (step == "pause") { op = 0xC3; operand = 0x7D; }
            else if (step == "stop")  { op = 0xC4; operand = 0x60; }
            else if (step == "rew")   { op = 0xC4; operand = 0x65; }
            else if (step == "ff")    { op = 0xC4; operand = 0x75; }
            else if (step == "eject") { op = 0xC1; operand = 0x60; }
            else rc = Usage();
            if (op)
            {
                UInt8 cmd[4] = { 0x00, kTape, op, operand };
                printf("%7.2f %s -> %s\n", Now() - t0, step.c_str(), Send(dev, cmd, 4).c_str());
            }
        }
    }

    dev->closeDevice();
    DestroyAVCDeviceController(controller);
    return rc;
}
