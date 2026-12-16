// cavc — plain-C interface to the FireWire AV/C deck and its isochronous stream.
//
// One cavc_deck owns the (exclusive) connection to the deck. Commands and the
// stream receiver share it, because the deck allows a single opener.
//
// Threading: call every function from one thread (the Swift control queue).
// Stream data is handled on the library's own real-time thread; results reach
// the caller through cavc_get_stats() and cavc_next_event().

#ifndef CAVC_H
#define CAVC_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cavc_deck cavc_deck;

// Return codes: 0 = ok, small positive = cavc error, otherwise a raw IOReturn.
enum {
    CAVC_OK            = 0,
    CAVC_ERR_NO_FW     = 1,   // could not create the device controller
    CAVC_ERR_NO_DEVICE = 2,   // no AV/C device on the bus
    CAVC_ERR_STATE     = 3,   // call not valid in the current state
    CAVC_ERR_FILE      = 4,   // could not create the output file (see errno in stats)
    CAVC_ERR_STREAM    = 5,   // could not create or start the receive stream
};
#define CAVC_IORETURN_EXCLUSIVE   ((int32_t)0xE00002C5)  // another process holds the deck
#define CAVC_IORETURN_NOT_PERMITTED ((int32_t)0xE00002BE) // macOS denied the open (Camera permission)

enum { CAVC_FORMAT_HDV = 1, CAVC_FORMAT_DV = 2 };

typedef struct { int32_t valid, h, m, s, f; } cavc_tc;
typedef struct { int32_t valid, year, month, day, hour, minute, second; } cavc_date;

typedef struct {
    uint64_t bytes;            // bytes written to the output file
    uint64_t units;            // TS packets (HDV) or frames (DV)
    uint64_t cc_errors;        // HDV: transport continuity breaks
    uint64_t sync_errors;      // HDV: packets not starting with 0x47
    uint64_t dv_dropped;       // DV: frames the receiver dropped
    uint64_t dv_corrupt;       // DV: frames flagged corrupt (still written)
    uint64_t dv_damaged;       // DV: frames with video blocks the deck could not read off tape
    uint64_t dv_bad_blocks_a;  // DV: unreadable video blocks in even DIF sequences (one head)
    uint64_t dv_bad_blocks_b;  // DV: unreadable video blocks in odd DIF sequences (the other head)
    uint64_t dv_wrong_mode;    // DV: packets in a different DV mode than expected
    uint64_t pictures;         // HDV: coded video frames seen
    uint64_t gops;             // HDV: GOP headers seen
    double   elapsed;          // seconds since the stream was started
    double   since_data;       // seconds since data last arrived (elapsed if never)
    int32_t  have_video, have_audio, have_aux;
    int32_t  width, height, bit_rate;
    double   frame_rate;
    cavc_tc   tc;              // latest timecode decoded from the stream
    cavc_date date;            // latest recording date/time decoded from the stream
    int32_t  write_errno;      // non-zero once a write has failed
    int32_t  running;
} cavc_stats;

enum {
    CAVC_EV_FIRST_DATA    = 1,  // first data after start, or after a gap
    CAVC_EV_DISCONTINUITY = 2,  // a: bit0 timecode jump, bit1 recording-date jump, bit2 first timecode of a run
    CAVC_EV_ERROR_BURST   = 3,  // count errors between offset and offset_end
    CAVC_EV_GAP           = 4,  // no data for `seconds`; stream resumed at offset
    CAVC_EV_STREAM_MSG    = 5,  // receiver message: a = msg, b = param
    CAVC_EV_DEVICE_MSG    = 6,  // IOKit device message: a = messageType
    CAVC_EV_LOG           = 7,  // library log line in text
    CAVC_EV_STREAM_INFO   = 8,  // stream layout learned (see stats)
};

typedef struct {
    int32_t  type;
    double   t;                 // seconds since stream start (0 if no stream)
    uint64_t offset;            // byte offset in the output file
    uint64_t offset_end;
    uint64_t count;
    double   seconds;
    uint32_t a, b;
    cavc_tc   tc_before, tc_after;
    cavc_date date_before, date_after;
    char     text[200];
} cavc_event;

// Find the first AV/C device and open it. On failure *out is NULL.
int32_t cavc_open(cavc_deck **out);
void    cavc_close(cavc_deck *deck);

const char *cavc_device_name(cavc_deck *deck);
const char *cavc_vendor_name(cavc_deck *deck);
uint64_t    cavc_guid(cavc_deck *deck);
int32_t     cavc_device_gone(cavc_deck *deck);

// Send one AV/C frame. *resp_len is in/out. Returns 0 or an IOReturn.
int32_t cavc_command(cavc_deck *deck, const uint8_t *cmd, uint32_t len,
                     uint8_t *resp, uint32_t *resp_len);

// Start receiving into a new file (fails if the path exists). dv_mode is the
// AV/C signal mode byte for DV (0x00 = NTSC DV25); ignored for HDV.
int32_t cavc_start(cavc_deck *deck, int32_t format, int32_t dv_mode, const char *path);
// Stop the receiver, flush and close the file. Safe to call when not running.
void    cavc_stop(cavc_deck *deck);
// fsync the output file.
void    cavc_sync(cavc_deck *deck);

void    cavc_get_stats(cavc_deck *deck, cavc_stats *out);
// Pop the oldest pending event. Returns 1 if *out was filled, 0 if none.
int32_t cavc_next_event(cavc_deck *deck, cavc_event *out);

#ifdef __cplusplus
}
#endif

#endif
