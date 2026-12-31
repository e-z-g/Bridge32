// The movies a guest makes itself (CreateMovieFile, NewMovieTrack, AddMediaSample), for the calls of movies.mm that answer about any movie.
#pragma once

#include "core/thunks/Thunks.h"

#include <CoreMedia/CMFormatDescription.h>
#include <cstdint>
#include <string>
#include <vector>

namespace b32::appkit {
// The handle of a written movie, or of one of its tracks. A track stands for its media too.
bool isWrittenMovie(GuestAddr movie);
bool isWrittenTrack(GuestAddr track);
int32_t writtenScale(GuestAddr movieOrTrack);     // a movie's time scale, or a track's media's
int32_t writtenDuration(GuestAddr movieOrTrack);  // in the movie's scale
int32_t writtenMediaDuration(GuestAddr track);    // in the media's scale
GuestAddr writtenTrack(GuestAddr movie, int32_t index, uint32_t type);  // 1 first; any type for 0
GuestAddr writtenMovieOf(GuestAddr track);
uint32_t writtenMediaType(GuestAddr track);
void writtenDimensions(GuestAddr track, int32_t &width, int32_t &height);  // Fixed
void setWrittenDimensions(GuestAddr track, int32_t width, int32_t height);
// movieedit.mm's: a change to a movie from a file, and saving it there.
bool changedImageDescription(GuestAddr movie, std::vector<uint8_t> &description);
void forgetMovieChanges(GuestAddr movie);
bool movieHasApertureModes(GuestAddr movie);
bool movieApertureSize(GuestAddr movie, uint32_t type, uint32_t size[2]);  // 'clef', 'prof' or 'enof', in Fixed
int32_t saveMovieChanges(GuestAddr movie);
std::string movieSourcePath(GuestAddr movie);
bool writeImageDescriptionBytes(Call &c, const std::vector<uint8_t> &bigEndian, GuestAddr handle);
bool writeImageDescription(Call &c, CMFormatDescriptionRef format, GuestAddr handle);  // imagedescription.mm
GuestAddr newWrittenMovie(Call &c);  // NewMovie, with no file yet
bool disposeWrittenMovie(Call &c, GuestAddr movie);
// A sample for a written media: AddMediaSample2's. `when` is its decode time.
int32_t addWrittenSample(Call &c, GuestAddr media, GuestAddr data, uint32_t size, uint32_t duration, int32_t shown, GuestAddr descriptionHandle, uint32_t count,
                         bool sync, int64_t *when);
void compressionSettings(GuestAddr component, uint32_t &quality, double &frameRate, int32_t &keyInterval);
// movies.mm's: a reference number for a movie's file, the file of one, and a movie opened from a path.
int16_t newMovieFileRef(const std::string &path);
GuestAddr openMovieAt(Call &c, const std::string &path);
std::string movieSourcePath(GuestAddr movie);  // the file an opened movie came from
// qddraw.mm's: a PixMap's pixels under a rectangle (all of it for 0) as R, G, B triples.
bool readPixMapRGB(Call &c, GuestAddr pixMapHandle, GuestAddr rect, std::vector<uint8_t> &rgb, int &width, int &height);
bool endCompressSequence(uint32_t sequence);
// The standard compression component ('scdi'), as an instance for OpenDefaultComponent.
GuestAddr newCompressionComponent(Call &c);
bool closeCompressionComponent(GuestAddr instance);
}  // namespace b32::appkit
