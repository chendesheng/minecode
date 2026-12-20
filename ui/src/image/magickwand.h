/*
  Private C surface translated into the UI package's `magickwand` module.

  The build supplies the generated ImageMagick configuration headers and the
  pinned codec include paths. Q8 and non-HDRI match the terminal's 8-bit
  channels; all other build options live in `native/magickwand.zig`.
*/
#ifndef MINECODE_IMAGE_MAGICKWAND_H
#define MINECODE_IMAGE_MAGICKWAND_H

#define MAGICKCORE_QUANTUM_DEPTH 8
#define MAGICKCORE_HDRI_ENABLE 0
#define MAGICKCORE_CHANNEL_MASK_DEPTH 32

#include <MagickWand/MagickWand.h>
#include <png.h>

/* Bounds GIF/ICO/TIFF reads to the first image before the blob is decoded. */
void MinecodeMagickSetFirstFrame(MagickWand *wand);

#endif
