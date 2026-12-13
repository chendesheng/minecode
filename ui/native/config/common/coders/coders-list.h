/*
  Static coder registration for the terminal image decoder.

  BMP, GIF and ICON are built into MagickCore. JPEG, PNG and TIFF use their
  pinned delegate libraries.
*/
#include "coders/coders-private.h"

AddMagickCoder(BMP)
AddMagickCoder(GIF)
AddMagickCoder(ICON)
AddMagickCoder(JPEG)
AddMagickCoder(PNG)
AddMagickCoder(TIFF)
