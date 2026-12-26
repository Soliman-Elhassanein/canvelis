#pragma once

#include <memory>

namespace cpuid {

class cpuinfo {
 public:
  struct impl;

  cpuinfo();
  ~cpuinfo();

  bool has_fpu() const;

  bool has_mmx() const;

  bool has_sse() const;

  bool has_sse2() const;

  bool has_sse3() const;

  bool has_ssse3() const;

  bool has_sse4_1() const;

  bool has_sse4_2() const;

  bool has_pclmulqdq() const;

  bool has_avx() const;

  bool has_avx2() const;

  bool has_avx512_f() const;

  bool has_avx512_dq() const;

  bool has_avx512_ifma() const;

  bool has_avx512_pf() const;

  bool has_avx512_er() const;

  bool has_avx512_cd() const;

  bool has_avx512_bw() const;

  bool has_avx512_vl() const;

  bool has_avx512_vbmi() const;

  bool has_avx512_vbmi2() const;

  bool has_avx512_vnni() const;

  bool has_avx512_bitalg() const;

  bool has_avx512_vpopcntdq() const;

  bool has_avx512_4vnniw() const;

  bool has_avx512_4fmaps() const;

  bool has_avx512_vp2intersect() const;

  bool has_f16c() const;

  bool has_neon() const;

 private:

  std::unique_ptr<impl> impl_;
};
}
