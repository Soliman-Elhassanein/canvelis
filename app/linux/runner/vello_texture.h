#ifndef RUNNER_VELLO_TEXTURE_H_
#define RUNNER_VELLO_TEXTURE_H_

#include <flutter_linux/flutter_linux.h>

typedef struct _VelloTextureChannel VelloTextureChannel;

VelloTextureChannel* vello_texture_channel_new(FlView* view);

void vello_texture_channel_free(VelloTextureChannel* channel);

#endif
