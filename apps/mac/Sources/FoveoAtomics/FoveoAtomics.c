#include "FoveoAtomics.h"
#include <stdatomic.h>
#include <stdlib.h>

struct FoveoAtomic {
    _Atomic int64_t value;
};

FoveoAtomic *foveo_atomic_create(int64_t initial) {
    FoveoAtomic *cell = malloc(sizeof(FoveoAtomic));
    if (cell) atomic_init(&cell->value, initial);
    return cell;
}

void foveo_atomic_destroy(FoveoAtomic *cell) { free(cell); }

int64_t foveo_atomic_load(const FoveoAtomic *cell) {
    return atomic_load_explicit(&((FoveoAtomic *)cell)->value, memory_order_acquire);
}

void foveo_atomic_store(FoveoAtomic *cell, int64_t value) {
    atomic_store_explicit(&cell->value, value, memory_order_release);
}

int64_t foveo_atomic_exchange(FoveoAtomic *cell, int64_t value) {
    return atomic_exchange_explicit(&cell->value, value, memory_order_acq_rel);
}

bool foveo_atomic_compare_exchange(FoveoAtomic *cell, int64_t expected, int64_t desired) {
    return atomic_compare_exchange_strong_explicit(&cell->value, &expected, desired, memory_order_acq_rel, memory_order_acquire);
}
