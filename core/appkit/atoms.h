// QuickTime's atom containers (atoms.mm), for the calls that give a component's settings as one.
#pragma once

#include "core/thunks/Thunks.h"

#include <cstdint>
#include <vector>

namespace b32::appkit {
GuestAddr newAtomContainer(Call &c);
// Adds an atom after its parent's other children. Parent 0 is the container. Returns the atom's offset, or 0.
uint32_t insertAtom(Call &c, GuestAddr container, uint32_t parent, uint32_t type, uint32_t id, const std::vector<uint8_t> &data = {});
uint32_t findAtom(Call &c, GuestAddr container, uint32_t parent, uint32_t type);  // the first of a type, or 0
std::vector<uint8_t> atomData(Call &c, GuestAddr container, uint32_t atom);
}  // namespace b32::appkit
