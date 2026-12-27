#pragma once

#include <intrin.h>

#include "cpuinfo_impl.h"
#include "extract_x86_flags.h"

namespace cpuid {

void init_cpuinfo(cpuinfo::impl& info) {
  int registers[4];

  __cpuid(registers, 0);
  uint32_t maximum_eax = registers[0];

  if (maximum_eax >= 1U) {
    __cpuid(registers, 1);
    extract_x86_flags(info, registers[2], registers[3]);
  }

  if (maximum_eax >= 7U) {
    __cpuidex(registers, 7, 0);
    extract_x86_extended_flags(info, registers[1], registers[2], registers[3]);
  }
}
}
