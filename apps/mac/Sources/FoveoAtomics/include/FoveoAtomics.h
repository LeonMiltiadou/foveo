// Lock-free 64-bit cells for Foveo Hands. The takeover tap's callback sits in the input path, so it
// only ever loads and stores these: no locks, no allocation, no waiting.
#ifndef FOVEO_ATOMICS_H
#define FOVEO_ATOMICS_H

#include <stdbool.h>
#include <stdint.h>

typedef struct FoveoAtomic FoveoAtomic;

FoveoAtomic *foveo_atomic_create(int64_t initial);
void foveo_atomic_destroy(FoveoAtomic *cell);
int64_t foveo_atomic_load(const FoveoAtomic *cell);
void foveo_atomic_store(FoveoAtomic *cell, int64_t value);
int64_t foveo_atomic_exchange(FoveoAtomic *cell, int64_t value);
bool foveo_atomic_compare_exchange(FoveoAtomic *cell, int64_t expected, int64_t desired);

#endif
