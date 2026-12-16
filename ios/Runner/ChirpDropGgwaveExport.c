#include "ggwave/ggwave.h"
#include <stddef.h>

// Anchors the C FFI symbols from native/ggwave/src/ggwave.cpp so Apple linkers
// preserve all functions for Dart DynamicLibrary.process() even with dead-strip.
const void * const chirpdrop_ggwave_symbol_table[] = {
  (const void *)&ggwave_setLogFile,
  (const void *)&ggwave_getDefaultParameters,
  (const void *)&ggwave_init,
  (const void *)&ggwave_free,
  (const void *)&ggwave_encode,
  (const void *)&ggwave_ndecode,
  NULL
};
