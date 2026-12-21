#ifndef RUNNER_VELLO_TEXTURE_H_
#define RUNNER_VELLO_TEXTURE_H_

#include <flutter/binary_messenger.h>
#include <flutter/texture_registrar.h>

#include <memory>

class VelloTextureChannel {
 public:
  VelloTextureChannel(flutter::BinaryMessenger* messenger,
                      flutter::TextureRegistrar* registrar);
  ~VelloTextureChannel();

  VelloTextureChannel(const VelloTextureChannel&) = delete;
  VelloTextureChannel& operator=(const VelloTextureChannel&) = delete;

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif
