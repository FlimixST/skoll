#pragma once

#define _GNU_SOURCE
#include <stddef.h>
#include <regex.h>

// regex_t embeds bitfields, so translate-c demotes it to an opaque type and it
// cannot be allocated directly. This aligned byte buffer has the right size and
// alignment; cast it to regex_t to call the POSIX regex functions.
typedef struct {
    _Alignas(max_align_t) unsigned char bytes[sizeof(regex_t)];
} skoll_regex_t;
