// The movies a guest makes itself (CreateMovieFile, NewMovieTrack, AddMediaSample), for the calls of movies.mm that answer about any movie.
#pragma once

#include "core/thunks/Thunks.h"

#include <CoreAudioTypes/CoreAudioTypes.h>
#include <CoreMedia/CMFormatDescription.h>
#include <cstdint>
#include <string>
#include <vector>

@class AVAsset;

namespace b32 { class GuestHeap; }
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
bool disposeWrittenMovie(GuestHeap &heap, GuestAddr movie);
GuestAddr newWritableMovie(GuestHeap &heap, const std::string &path);  // one with a new file at the path, or with none yet for ""; 0 if the file cannot be made
bool flattenMovie(GuestAddr movie, const std::string &path);           // the whole movie in one file
std::string finishedMoviePath(GuestAddr movie);                        // its file with all that was written, or the one it was opened from
bool exportMovie(AVAsset *asset, const std::string &to, uint32_t type);  // movieexport.mm: in the kind of file that the path's extension says, or the type
// soundconverter.mm's: the sound media of a movie from a file with no picture, in its own time scale.
// A movie's track, and its media, is the movie's address and 8. The sound of a movie that has a picture too is at 12, so the two differ. The
// addresses are multiples of 16.
inline bool isSoundOfPicture(GuestAddr track) { return (track & 15) == 12; }
inline GuestAddr movieOfTrack(GuestAddr track) { return track <= 8 ? 0 : isSoundOfPicture(track) ? track - 12 : track - 8; }
bool soundMediaTiming(GuestAddr media, int32_t &scale, int32_t &duration);
uint32_t soundDescriptionCount(GuestAddr media);
bool describeSoundMedia(Call &c, GuestAddr media, int32_t index, GuestAddr handle);
void forgetSoundMedia(GuestAddr movie);
// The average bit rate, the sample rate and the channels in AAC settings, atoms with an 'esds' among them.
bool readAudioSettings(const uint8_t *settings, size_t size, uint32_t &bitRate, double &rate, uint32_t &channels);
bool writeSoundDescription(Call &c, CMAudioFormatDescriptionRef format, uint32_t kind, GuestAddr handle);  // imagedescription.mm
// A sample for a written media: AddMediaSample2's. `when` is its decode time.
int32_t addWrittenSample(Call &c, GuestAddr media, GuestAddr data, uint32_t size, uint32_t duration, int32_t shown, GuestAddr descriptionHandle, uint32_t count,
                         bool sync, int64_t *when);
// A picture, as R, G, B triples, at the end of the movie's picture track, which the first one makes. 0, or a QuickTime error.
int32_t addMovieImage(GuestHeap &heap, GuestAddr movie, const std::vector<uint8_t> &rgb, int width, int height, int64_t duration, int32_t scale, uint32_t type,
                      uint32_t quality, int32_t trackScale);
void compressionSettings(GuestAddr component, uint32_t &quality, double &frameRate, int32_t &keyInterval);
// movies.mm's: a reference number for a movie's file, the file of one, and a movie opened from a path.
int16_t newMovieFileRef(const std::string &path);
GuestAddr openMovieAt(Call &c, const std::string &path);
std::string movieSourcePath(GuestAddr movie);  // the file an opened movie came from
// qddraw.mm's: a PixMap's pixels under a rectangle (all of it for 0) as R, G, B triples.
bool readPixMapRGB(Call &c, GuestAddr pixMapHandle, GuestAddr rect, std::vector<uint8_t> &rgb, int &width, int &height);
bool endCompressSequence(uint32_t sequence);
// The standard compression component ('scdi') or the movie exporter ('spit'), as an instance for OpenDefaultComponent.
GuestAddr newCompressionComponent(Call &c, uint32_t type, uint32_t subtype);
bool closeCompressionComponent(GuestAddr instance);
bool isCompressionComponent(GuestAddr instance);
// soundsettings.mm: the sound format an instance is set to
void forgetSoundSettings(GuestAddr instance);
AudioStreamBasicDescription soundFormat(GuestAddr instance);
void setSoundFormat(GuestAddr instance, const AudioStreamBasicDescription &format);
}  // namespace b32::appkit
