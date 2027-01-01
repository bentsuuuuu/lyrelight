#ifndef LYRELIGHT_FFI_H
#define LYRELIGHT_FFI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Current C ABI version. The Core Audio ring buffer lands on this surface later.
uint32_t lyrelight_c_abi_version(void);

#ifdef __cplusplus
}
#endif

#endif /* LYRELIGHT_FFI_H */
