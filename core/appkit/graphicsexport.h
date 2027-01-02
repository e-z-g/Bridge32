// QuickTime's graphics exporters (graphicsexport.mm), for the Component Manager's calls in quickdraw.mm.
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include "core/mem/GuestMemory.h"

namespace b32 {
struct Call;
}

namespace b32::appkit {
// An exporter of a file type (0 for any), or 0 when nothing here writes it.
GuestAddr newGraphicsExporter(Call &c, uint32_t type);
bool closeGraphicsExporter(GuestAddr instance);
// A graphics importer's image, retained, or null (quickdraw.mm).
CGImageRef importedImage(GuestAddr importer);
}  // namespace b32::appkit
