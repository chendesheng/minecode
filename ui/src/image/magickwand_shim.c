/*
  Private MagickWand controls that the public C API does not expose.

  The terminal preview always displays frame/page zero. Limiting `number_scenes`
  before the blob is read lets the pinned GIF, ICO and TIFF coders stop after the
  first frame instead of decoding the whole sequence and then selecting frame
  zero. This header is private to the pinned ImageMagick version.
*/
#include "MagickWand/MagickWand.h"
#if defined(_WIN32)
# include <process.h>
#else
# include <unistd.h>
#endif
#include "MagickWand/magick-wand-private.h"

void MinecodeMagickSetFirstFrame(MagickWand *wand)
{
  if (wand == (MagickWand *) NULL)
    return;
  wand->image_info->number_scenes=1;
  wand->image_info->scene=0;
}
