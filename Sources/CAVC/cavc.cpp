// cavc — see include/cavc.h.

#include "AVCVideoServices.h"
#include "dvmeta.h"
#include "cavc.h"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <mutex>
#include <unistd.h>
#include <vector>

using namespace AVS;

namespace {

double Mono()
{
    using namespace std::chrono;
    return duration<double>(steady_clock::now().time_since_epoch()).count();
}

const size_t kMaxEvents = 20000;
const double kBurstQuietSeconds = 2.0;   // an error burst ends after this long without errors
const double kGapSeconds = 0.5;          // data pause that counts as a gap

cavc_tc ToTc(const tapecap::TapeMeta &m)
{
    cavc_tc t = {0, 0, 0, 0, 0};
    if (m.haveTc) { t.valid = 1; t.h = m.tcH; t.m = m.tcM; t.s = m.tcS; t.f = m.tcF; }
    return t;
}

cavc_date ToDate(const tapecap::TapeMeta &m)
{
    cavc_date d = {0, 0, 0, 0, 0, 0, 0};
    if (m.haveDate)
    { d.valid = 1; d.year = m.year; d.month = m.month; d.day = m.day;
      d.hour = m.hour; d.minute = m.minute; d.second = m.second; }
    return d;
}

long TcFrames(const cavc_tc &t) { return ((t.h * 60L + t.m) * 60L + t.s) * 30L + t.f; }

// Seconds on a simplified calendar; only differences between nearby values matter.
long long DateSeconds(const cavc_date &d)
{
    return ((((d.year * 372LL + d.month * 31LL + d.day) * 24 + d.hour) * 60 + d.minute) * 60) + d.second;
}

} // namespace

struct cavc_deck
{
    AVCDeviceController *controller = nullptr;
    AVCDevice           *dev        = nullptr;
    StringLogger        *logger     = nullptr;
    AVCDeviceStream     *stream     = nullptr;
    std::atomic<bool>    gone{false};

    // --- stream state: written on the receive thread, read under `mu` ---
    std::mutex            mu;
    std::deque<cavc_event> events;
    cavc_stats            stats{};
    int                   fd = -1;
    int                   format = 0;
    double                startMono = 0;
    double                lastDataMono = 0;
    bool                  sawData = false;
    bool                  announcedInfo = false;

    tapecap::HdvTsParser *hdv = nullptr;
    std::vector<uint8_t>  batch;

    // discontinuity tracking
    cavc_tc   prevTc{};
    cavc_date prevDate{};

    // error-burst tracking
    bool      burstOpen = false;
    uint64_t  burstStart = 0, burstEnd = 0, burstCount = 0;
    double    burstLastMono = 0, burstStartT = 0;
    cavc_tc   burstTcStart{};
    uint64_t  lastErrTotal = 0;

    void push(const cavc_event &e)   // caller holds mu
    {
        if (events.size() >= kMaxEvents) events.pop_front();
        events.push_back(e);
    }

    void pushSimple(int type, uint32_t a, uint32_t b, const char *text = nullptr)
    {
        cavc_event e{};
        e.type = type; e.a = a; e.b = b;
        e.t = startMono > 0 ? Mono() - startMono : 0;
        if (text) { strncpy(e.text, text, sizeof e.text - 1); }
        std::lock_guard<std::mutex> lk(mu);
        e.offset = stats.bytes;
        push(e);
    }

    void closeBurst()   // caller holds mu
    {
        if (!burstOpen) return;
        cavc_event e{};
        e.type = CAVC_EV_ERROR_BURST;
        e.t = burstStartT;
        e.offset = burstStart; e.offset_end = burstEnd; e.count = burstCount;
        e.seconds = burstLastMono - (startMono + burstStartT);
        e.tc_before = burstTcStart; e.tc_after = stats.tc;
        push(e);
        burstOpen = false;
    }

    // Called on the receive thread after each batch, with mu held.
    void afterBatch(uint64_t offsetBefore, const tapecap::TapeMeta *meta, uint64_t errTotal)
    {
        const double now = Mono();
        const double t = now - startMono;

        if (!sawData || now - lastDataMono > kGapSeconds)
        {
            cavc_event e{};
            e.t = t; e.offset = offsetBefore;
            if (sawData)
            {
                e.type = CAVC_EV_GAP; e.seconds = now - lastDataMono;
                e.tc_before = prevTc; e.date_before = prevDate;
                push(e);
                // After a gap the next timecode starts a new run by definition.
                prevTc = cavc_tc{}; prevDate = cavc_date{};
            }
            e.type = CAVC_EV_FIRST_DATA; e.seconds = 0; e.tc_before = cavc_tc{}; e.date_before = cavc_date{};
            push(e);
            sawData = true;
        }
        lastDataMono = now;

        if (meta)
        {
            cavc_tc tc = ToTc(*meta);
            cavc_date date = ToDate(*meta);
            uint32_t flags = 0;
            if (tc.valid && !prevTc.valid) flags |= 4;   // first timecode of a run
            if (tc.valid && prevTc.valid)
            {
                long d = TcFrames(tc) - TcFrames(prevTc);
                if (d < 0 || d > 20) flags |= 1;
            }
            if (date.valid && prevDate.valid)
            {
                long long d = DateSeconds(date) - DateSeconds(prevDate);
                if (d < 0 || d > 2) flags |= 2;
            }
            if (flags)
            {
                cavc_event e{};
                e.type = CAVC_EV_DISCONTINUITY; e.t = t; e.offset = offsetBefore; e.a = flags;
                e.tc_before = prevTc; e.tc_after = tc;
                e.date_before = prevDate; e.date_after = date;
                push(e);
            }
            if (tc.valid) { prevTc = tc; stats.tc = tc; }
            if (date.valid) { prevDate = date; stats.date = date; }
        }

        if (errTotal > lastErrTotal)
        {
            if (!burstOpen)
            {
                burstOpen = true; burstStart = offsetBefore; burstCount = 0;
                burstStartT = t; burstTcStart = stats.tc;
            }
            burstCount += errTotal - lastErrTotal;
            burstEnd = stats.bytes;
            burstLastMono = now;
            lastErrTotal = errTotal;
        }
        else if (burstOpen && now - burstLastMono > kBurstQuietSeconds)
            closeBurst();
    }
};

namespace {

void LogProc(char *s, void *refcon)
{
    cavc_deck *d = static_cast<cavc_deck *>(refcon);
    if (!s || !*s) return;
    char buf[200];
    strncpy(buf, s, sizeof buf - 1); buf[sizeof buf - 1] = 0;
    size_t n = strlen(buf);
    while (n && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) buf[--n] = 0;
    if (n) d->pushSimple(CAVC_EV_LOG, 0, 0, buf);
}

IOReturn DeviceMessageProc(AVCDevice *, natural_t messageType, void *, void *refcon)
{
    cavc_deck *d = static_cast<cavc_deck *>(refcon);
    if (messageType == kIOMessageServiceIsTerminated || messageType == kIOMessageServiceIsRequestingClose)
        d->gone.store(true);
    d->pushSimple(CAVC_EV_DEVICE_MSG, (uint32_t)messageType, 0);
    return kIOReturnSuccess;
}

void MpegMessageProc(UInt32 msg, UInt32 p1, UInt32, void *refcon)
{
    static_cast<cavc_deck *>(refcon)->pushSimple(CAVC_EV_STREAM_MSG, msg, p1);
}

void DvMessageProc(UInt32 msg, UInt32 p1, UInt32, void *refcon)
{
    static_cast<cavc_deck *>(refcon)->pushSimple(CAVC_EV_STREAM_MSG, msg, p1);
}

bool WriteAll(cavc_deck *d, const uint8_t *p, size_t n)   // mu held
{
    while (n)
    {
        ssize_t w = write(d->fd, p, n);
        if (w < 0)
        {
            if (errno == EINTR) continue;
            d->stats.write_errno = errno;
            return false;
        }
        p += w; n -= (size_t)w;
    }
    return true;
}

// HDV: a batch of complete 188-byte TS packets.
IOReturn MpegDataProc(UInt32 count, UInt32 **ppBuf, void *refcon)
{
    cavc_deck *d = static_cast<cavc_deck *>(refcon);
    d->batch.resize((size_t)count * 188);
    uint64_t sync = 0;
    for (UInt32 i = 0; i < count; i++)
    {
        const uint8_t *pkt = reinterpret_cast<const uint8_t *>(ppBuf[i]);
        memcpy(&d->batch[(size_t)i * 188], pkt, 188);
        if (pkt[0] != 0x47) sync++;
        else d->hdv->Feed(pkt);
    }
    tapecap::TapeMeta meta;
    bool haveMeta = d->hdv->Latest(&meta);
    tapecap::HdvStats hs = d->hdv->Stats();

    std::lock_guard<std::mutex> lk(d->mu);
    if (d->fd < 0 || d->stats.write_errno) return kIOReturnSuccess;
    uint64_t before = d->stats.bytes;
    if (!WriteAll(d, d->batch.data(), d->batch.size())) return kIOReturnSuccess;
    d->stats.bytes += d->batch.size();
    d->stats.units += count;
    d->stats.sync_errors += sync;
    d->stats.cc_errors = hs.ccErrors;
    d->stats.pictures = hs.pictures;
    d->stats.gops = hs.gops;
    d->stats.have_video = hs.haveVideo; d->stats.have_audio = hs.haveAudio; d->stats.have_aux = hs.haveAux;
    if (hs.haveSeq)
    { d->stats.width = hs.width; d->stats.height = hs.height; d->stats.bit_rate = hs.bitRate; d->stats.frame_rate = hs.frameRate; }
    d->afterBatch(before, haveMeta ? &meta : nullptr, d->stats.cc_errors + d->stats.sync_errors);
    if (!d->announcedInfo && hs.haveStreams && hs.haveSeq)
    {
        d->announcedInfo = true;
        cavc_event e{}; e.type = CAVC_EV_STREAM_INFO; e.t = Mono() - d->startMono; e.offset = before;
        d->push(e);
    }
    return kIOReturnSuccess;
}

// DV: one call per frame (or per receiver complaint).
IOReturn DvFrameProc(DVFrameReceiveMessage msg, DVReceiveFrame *frame, void *refcon)
{
    cavc_deck *d = static_cast<cavc_deck *>(refcon);
    std::lock_guard<std::mutex> lk(d->mu);
    uint64_t before = d->stats.bytes;

    if (msg == kDVFrameDropped) d->stats.dv_dropped++;
    else if (msg == kDVFrameWrongMode) d->stats.dv_wrong_mode++;
    else if (frame && frame->pFrameData && frame->frameLen)
    {
        tapecap::TapeMeta meta;
        bool haveMeta = tapecap::DvParseFrame(frame->pFrameData, frame->frameLen, &meta);
        if (msg == kDVFrameCorrupted) d->stats.dv_corrupt++;
        tapecap::DvDamage damage;
        tapecap::DvCountDamage(frame->pFrameData, frame->frameLen, &damage);
        if (damage.blocks)
        {
            d->stats.dv_damaged++;
            d->stats.dv_bad_blocks_a += damage.head[0];
            d->stats.dv_bad_blocks_b += damage.head[1];
        }
        if (d->fd >= 0 && !d->stats.write_errno && WriteAll(d, frame->pFrameData, frame->frameLen))
        {
            d->stats.bytes += frame->frameLen;
            d->stats.units++;
        }
        frame->pDVReceiver->releaseFrame(frame);
        d->afterBatch(before, haveMeta ? &meta : nullptr,
                      d->stats.dv_dropped + d->stats.dv_corrupt + d->stats.dv_damaged);
        return kIOReturnSuccess;
    }
    // Dropped frames count as errors but must not be mistaken for data arriving.
    uint64_t errTotal = d->stats.dv_dropped + d->stats.dv_corrupt + d->stats.dv_damaged;
    if (errTotal > d->lastErrTotal && d->sawData)
    {
        if (!d->burstOpen)
        {
            d->burstOpen = true; d->burstStart = before; d->burstCount = 0;
            d->burstStartT = Mono() - d->startMono; d->burstTcStart = d->stats.tc;
        }
        d->burstCount += errTotal - d->lastErrTotal;
        d->burstEnd = before; d->burstLastMono = Mono();
    }
    d->lastErrTotal = errTotal;
    return kIOReturnSuccess;
}

} // namespace

extern "C" {

int32_t cavc_open(cavc_deck **out)
{
    *out = nullptr;
    cavc_deck *d = new cavc_deck;
    d->logger = new StringLogger(LogProc, d);
    if (CreateAVCDeviceController(&d->controller, nullptr, nullptr) != kIOReturnSuccess || !d->controller)
    { delete d->logger; delete d; return CAVC_ERR_NO_FW; }

    for (int i = 0; i < 30 && CFArrayGetCount(d->controller->avcDeviceArray) == 0; i++) usleep(100 * 1000);
    if (CFArrayGetCount(d->controller->avcDeviceArray) == 0)
    { DestroyAVCDeviceController(d->controller); delete d->logger; delete d; return CAVC_ERR_NO_DEVICE; }
    usleep(400 * 1000);   // let capability discovery settle

    d->dev = (AVCDevice *)CFArrayGetValueAtIndex(d->controller->avcDeviceArray, 0);
    d->dev->discoverAVCDeviceCapabilities();
    IOReturn r = d->dev->openDevice(DeviceMessageProc, d);
    if (r != kIOReturnSuccess)
    { DestroyAVCDeviceController(d->controller); delete d->logger; delete d; return (int32_t)r; }
    *out = d;
    return CAVC_OK;
}

void cavc_close(cavc_deck *d)
{
    if (!d) return;
    cavc_stop(d);
    if (d->dev) d->dev->closeDevice();
    if (d->controller) DestroyAVCDeviceController(d->controller);
    delete d->logger;
    delete d;
}

const char *cavc_device_name(cavc_deck *d) { return d->dev->deviceName; }
const char *cavc_vendor_name(cavc_deck *d) { return d->dev->vendorName; }
uint64_t    cavc_guid(cavc_deck *d)        { return d->dev->guid; }
int32_t     cavc_device_gone(cavc_deck *d) { return d->gone.load() ? 1 : 0; }

int32_t cavc_command(cavc_deck *d, const uint8_t *cmd, uint32_t len, uint8_t *resp, uint32_t *respLen)
{
    UInt32 n = *respLen;
    IOReturn r = d->dev->AVCCommand(cmd, len, resp, &n);
    *respLen = n;
    return (int32_t)r;
}

int32_t cavc_start(cavc_deck *d, int32_t format, int32_t dvMode, const char *path)
{
    if (d->stream) return CAVC_ERR_STATE;
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0644);
    {
        std::lock_guard<std::mutex> lk(d->mu);
        d->stats = cavc_stats{};
        if (fd < 0) { d->stats.write_errno = errno; return CAVC_ERR_FILE; }
        d->fd = fd;
        d->format = format;
        d->startMono = Mono();
        d->lastDataMono = 0;
        d->sawData = false;
        d->announcedInfo = false;
        d->prevTc = cavc_tc{}; d->prevDate = cavc_date{};
        d->burstOpen = false; d->lastErrTotal = 0;
        d->stats.running = 1;
    }
    delete d->hdv;
    d->hdv = new tapecap::HdvTsParser;

    if (format == CAVC_FORMAT_HDV)
        d->stream = d->dev->CreateMPEGReceiverForDevicePlug(0, MpegDataProc, d, MpegMessageProc, d, d->logger);
    else
        d->stream = d->dev->CreateDVReceiverForDevicePlug(0, DvFrameProc, d, DvMessageProc, d, d->logger,
                                                          kCyclesPerDVReceiveSegment * 2,
                                                          kNumDVReceiveSegments, (UInt8)dvMode);
    if (d->stream && d->dev->StartAVCDeviceStream(d->stream) != kIOReturnSuccess)
    {
        d->dev->DestroyAVCDeviceStream(d->stream);
        d->stream = nullptr;
    }
    if (!d->stream)
    {
        std::lock_guard<std::mutex> lk(d->mu);
        close(d->fd); d->fd = -1; d->stats.running = 0;
        unlink(path);   // nothing was written
        return CAVC_ERR_STREAM;
    }
    return CAVC_OK;
}

void cavc_stop(cavc_deck *d)
{
    if (d->stream)
    {
        d->dev->StopAVCDeviceStream(d->stream);
        d->dev->DestroyAVCDeviceStream(d->stream);
        d->stream = nullptr;
    }
    std::lock_guard<std::mutex> lk(d->mu);
    d->closeBurst();
    if (d->fd >= 0)
    {
        fsync(d->fd);
        close(d->fd);
        d->fd = -1;
    }
    d->stats.running = 0;
}

void cavc_sync(cavc_deck *d)
{
    int fd;
    { std::lock_guard<std::mutex> lk(d->mu); fd = d->fd >= 0 ? dup(d->fd) : -1; }
    if (fd >= 0) { fsync(fd); close(fd); }
}

void cavc_get_stats(cavc_deck *d, cavc_stats *out)
{
    std::lock_guard<std::mutex> lk(d->mu);
    // Close a burst that has gone quiet even if no more data arrives.
    if (d->burstOpen && Mono() - d->burstLastMono > kBurstQuietSeconds) d->closeBurst();
    *out = d->stats;
    if (d->startMono > 0)
    {
        out->elapsed = Mono() - d->startMono;
        out->since_data = d->sawData ? Mono() - d->lastDataMono : out->elapsed;
    }
}

int32_t cavc_next_event(cavc_deck *d, cavc_event *out)
{
    std::lock_guard<std::mutex> lk(d->mu);
    if (d->events.empty()) return 0;
    *out = d->events.front();
    d->events.pop_front();
    return 1;
}

} // extern "C"
