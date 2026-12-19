// tcmap — per-frame timecode and damage map of one capture file, using hdvcap's own parser.
// Build: see compare.py (it compiles this on first use).
//   tcmap dv <file>  -> one line per frame: "tc blocks headA headB" (tc is "-" when unreadable)
//   tcmap hdv <file> -> one line per timecode or CC-error change: "offset pictures ccErrors tc date"
#include "dvmeta.h"
#include <cstdio>
#include <cstring>
#include <vector>
int main(int argc, char **argv) {
    FILE *f = fopen(argv[2], "rb"); if (!f) return 1;
    if (!strcmp(argv[1], "dv")) {
        std::vector<uint8_t> b(120000);
        while (fread(b.data(), 1, b.size(), f) == b.size()) {
            tapecap::TapeMeta m; tapecap::DvParseFrame(b.data(), b.size(), &m);
            tapecap::DvDamage d; tapecap::DvCountDamage(b.data(), b.size(), &d);
            if (m.haveTc) printf("%02d:%02d:%02d:%02d", m.tcH, m.tcM, m.tcS, m.tcF); else printf("-");
            printf(" %d %d %d\n", d.blocks, d.head[0], d.head[1]);
        }
    } else {
        tapecap::HdvTsParser p; std::vector<uint8_t> b(188 * 4096);
        unsigned long long off = 0; char last[32] = ""; unsigned long long lastCc = 0;
        size_t n;
        while ((n = fread(b.data(), 1, b.size(), f)) >= 188) {
            for (size_t i = 0; i + 188 <= n; i += 188) {
                if (b[i] == 0x47) p.Feed(&b[i]);
                tapecap::TapeMeta m; tapecap::HdvStats s = p.Stats();
                char tc[32] = "-";
                if (p.Latest(&m) && m.haveTc) snprintf(tc, sizeof tc, "%02d:%02d:%02d:%02d", m.tcH, m.tcM, m.tcS, m.tcF);
                if (strcmp(tc, last) || s.ccErrors != lastCc) {
                    printf("%llu %llu %llu %s %04d-%02d-%02d_%02d:%02d:%02d\n", off + i, s.pictures, s.ccErrors, tc,
                           m.year, m.month, m.day, m.hour, m.minute, m.second);
                    strcpy(last, tc); lastCc = s.ccErrors;
                }
            }
            off += n - n % 188;
            if (n % 188) fseek(f, -(long)(n % 188), SEEK_CUR);
        }
    }
}
