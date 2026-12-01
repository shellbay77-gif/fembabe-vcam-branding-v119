// Host unit test for the injection gate (runs on the macOS CI runner).
#include <stdio.h>
#include "Gate.h"

#define CHECK(cond) do { if (!(cond)) { printf("FAIL line %d: %s\n", __LINE__, #cond); return 1; } } while (0)

int main(void) {
    const uint64_t marker = 0xFFFFFFFF00000000ull;
    // value observed on the device while injecting
    const uint64_t seen = 0xFFFFFFFF001EADF7ull;
    CHECK(FBHeartbeatMarked(seen));
    CHECK(!FBHeartbeatMarked(0));
    CHECK(!FBHeartbeatMarked(0x001EADF7ull));

    // fresh / stale on the clock
    CHECK(FBHeartbeatFresh(marker | 1000, 1000));
    CHECK(FBHeartbeatFresh(marker | 1000, 1030));   // 3.0 s old
    CHECK(!FBHeartbeatFresh(marker | 1000, 1031));  // 3.1 s old
    CHECK(!FBHeartbeatFresh(0 | 1000, 1000));       // no marker
    CHECK(FBHeartbeatFresh(marker | 0xFFFFFFF0u, 0x100000005ull)); // 32-bit wrap

    // decision: fresh on either clock, else recent change
    CHECK(FBInjectionActiveDecision(marker | 500, 510, 99999, 10, 0, 0));
    CHECK(FBInjectionActiveDecision(marker | 500, 99999, 505, 10, 0, 0));
    CHECK(!FBInjectionActiveDecision(marker | 500, 99999, 99999, 10, 0, 0));
    CHECK(FBInjectionActiveDecision(marker | 500, 99999, 99999, 10, 9, 1));  // changed 1 tick ago
    CHECK(!FBInjectionActiveDecision(marker | 500, 99999, 99999, 10, 5, 1)); // changed 5 ticks ago
    CHECK(!FBInjectionActiveDecision(500, 500, 500, 10, 10, 1));             // unmarked never active
    printf("gate tests passed\n");
    return 0;
}
