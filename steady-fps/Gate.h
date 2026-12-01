// Pure decision logic for FemBabeSteadyFPS, kept separate so CI can unit-test it on the host.
#pragma once
#include <stdint.h>

// VCCamGraph (cameracaptured) publishes "com.apple.avfcache.inj" as a heartbeat while it injects:
//   state = 0xFFFFFFFF00000000 | (uptime_ns / 100000000)   -> high 32 bits = marker, low 32 bits = time in 0.1 s
static inline int FBHeartbeatMarked(uint64_t state) {
    return (state >> 32) == 0xFFFFFFFFull;
}

// Fresh = marked and stamped within the last 3 s of the given clock (0.1 s units). Wrap-safe.
static inline int FBHeartbeatFresh(uint64_t state, uint64_t now_ds) {
    if (!FBHeartbeatMarked(state)) return 0;
    uint32_t stamp = (uint32_t)state;
    uint32_t age = (uint32_t)((uint32_t)now_ds - stamp);
    return age <= 30;
}

// Injection is treated as active if the heartbeat is fresh on either uptime clock, or if it changed
// within the last 2 one-second ticks (covers any clock mismatch).
static inline int FBInjectionActiveDecision(uint64_t state, uint64_t uptime_ds, uint64_t monotonic_ds,
                                            uint64_t tick, uint64_t last_change_tick, int have_change) {
    if (!FBHeartbeatMarked(state)) return 0;
    if (FBHeartbeatFresh(state, uptime_ds) || FBHeartbeatFresh(state, monotonic_ds)) return 1;
    return have_change && (tick - last_change_tick) <= 2;
}
