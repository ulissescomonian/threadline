// Exposes only the decoder of the vendored Zstandard library to Swift.
#ifndef THREADLINE_CZSTD_H
#define THREADLINE_CZSTD_H

#define ZSTD_STATIC_LINKING_ONLY
#include "../lib/zstd.h"

#endif
