/*
  Static coder registration for the terminal image decoder.

  Kept to the five coders linked by the UI package: BMP and GIF are built into
  MagickCore; JPEG, PNG and TIFF use their pinned delegate libraries.
*/
#include "coders/coders-private.h"

AddMagickCoder(BMP)
AddMagickCoder(GIF)
AddMagickCoder(JPEG)
AddMagickCoder(PNG)
AddMagickCoder(TIFF)
