#pragma once

#include <stdint.h>

// Hosts Audio Units that support ARA: a document with recordings (sources),
// one set of edits per clip (modifications), and rendering them. Called from
// Swift through @_silgen_name (ARAClipHost.swift). Everything on the main
// thread, except MyDAWARARender and the read callbacks.

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MyDAWARADocument MyDAWARADocument;
typedef struct MyDAWARASource MyDAWARASource;
typedef struct MyDAWARAModification MyDAWARAModification;
typedef struct MyDAWARARenderer MyDAWARARenderer;
typedef struct MyDAWARATrack MyDAWARATrack;
typedef struct MyDAWARARegion MyDAWARARegion;
typedef struct MyDAWARAEditor MyDAWARAEditor;

// `source` is the pointer given to MyDAWARAAddSource. Each reader is used by
// one thread at a time, several readers of a source at the same time. What
// cannot be read: return 0.
typedef void* (*MyDAWARAOpenReader)(void* source);
typedef int (*MyDAWARARead)(void* reader, int64_t position, int64_t frames, float* const* channels);
typedef void (*MyDAWARACloseReader)(void* reader);

// What can go wrong: a plug-in that raised an exception is not called any
// more. Calls then do nothing and return null or 0.

// Null when the plug-in is not there, does not support ARA 2 or failed.
MyDAWARADocument* MyDAWARAOpenDocument(
    uint32_t type, uint32_t subtype, uint32_t manufacturer,
    MyDAWARAOpenReader open, MyDAWARARead read, MyDAWARACloseReader close);
// Removes what is still in it, renderers included. 0 when the plug-in has
// failed: the document is then still there and may still read recordings.
int MyDAWARACloseDocument(MyDAWARADocument* document);
// A document whose only purpose is to tell the plug-in the song (SetSong),
// which hands it on to an instrument of its maker. It holds one silent clip,
// unseen and unheard; without one the instrument does not connect.
MyDAWARADocument* MyDAWARAOpenBridge(uint32_t type, uint32_t subtype, uint32_t manufacturer);
// The format the plug-in saves edits in, and whether it reads another one.
const char* MyDAWARAArchiveID(MyDAWARADocument* document);
int MyDAWARACanRead(MyDAWARADocument* document, const char* archiveID);
// Whether its license allows editing now. Without one Melodyne reports no
// error anywhere and renders edits wrongly.
int MyDAWARAIsLicensed(MyDAWARADocument* document);
// For a plug-in that hangs in MyDAWARARender: not called any more either.
void MyDAWARAAbandon(MyDAWARADocument* document);
int MyDAWARAIsBroken(MyDAWARADocument* document);
// Delivers what the plug-in has to report (the end of an analysis).
void MyDAWARAPoll(MyDAWARADocument* document);

MyDAWARASource* MyDAWARAAddSource(
    MyDAWARADocument* document, void* source, const char* name, const char* objectID,
    int64_t frames, double sampleRate, int32_t channels);
void MyDAWARARemoveSource(MyDAWARASource* source);
void MyDAWARAStartAnalysis(MyDAWARASource* source);
// 0...1 while it runs, 1 when there is nothing (more) to analyse.
double MyDAWARAAnalysisProgress(MyDAWARASource* source);

MyDAWARAModification* MyDAWARAAddModification(MyDAWARASource* source, const char* name, const char* objectID);
// The name its edits are stored under.
const char* MyDAWARAObjectID(MyDAWARAModification* modification);
void MyDAWARARemoveModification(MyDAWARAModification* modification);

// The state of a source's analysis or of one clip's edits. `savedID`: the
// object ID it was stored under. Edits can only be restored once their
// source is analysed.
typedef void (*MyDAWARAStored)(void* context, const void* bytes, int64_t length);
int MyDAWARAStoreSource(MyDAWARASource* source, void* context, MyDAWARAStored stored);
int MyDAWARARestoreSource(MyDAWARASource* source, const void* bytes, int64_t length, const char* archiveID, const char* savedID);
int MyDAWARAStoreModification(MyDAWARAModification* modification, void* context, MyDAWARAStored stored);
int MyDAWARARestoreModification(MyDAWARAModification* modification, const void* bytes, int64_t length, const char* archiveID, const char* savedID);

// Renders a part of a recording (in seconds) with its edits, at the
// recording's own rate and channels.
MyDAWARARenderer* MyDAWARAMakeRenderer(MyDAWARAModification* modification, double start, double duration);
void MyDAWARAFreeRenderer(MyDAWARARenderer* renderer);
// Any thread. 0 when the plug-in failed or `write` returned 0.
typedef int (*MyDAWARAWrite)(void* context, const float* const* channels, int32_t frames);
int MyDAWARARender(MyDAWARARenderer* renderer, int64_t frames, void* context, MyDAWARAWrite write);

// MARK: The plug-in's window

// What its own transport buttons ask for; called from any thread.
void MyDAWARASetTransport(void (*play)(void), void (*stop)(void), void (*locate)(double seconds));
// 1 while the main thread is in a call to a plug-in; any thread.
int MyDAWARAIsInCall(void);

// Whether the sound of the edits has changed since the last time.
int MyDAWARATakeChange(MyDAWARAModification* modification);
// Whether they leave the recording as it is.
int MyDAWARAIsUnedited(MyDAWARAModification* modification);

// Tempos as points the time runs straight between (two or more), and the
// bars, in quarter notes.
void MyDAWARASetSong(
    MyDAWARADocument* document, const double* times, const double* quarters, int32_t tempoCount,
    const double* barQuarters, const int32_t* numerators, const int32_t* denominators, int32_t barCount);

MyDAWARATrack* MyDAWARAAddTrack(MyDAWARADocument* document, const char* name);
// Once its regions are gone.
void MyDAWARARemoveTrack(MyDAWARATrack* track);

// Puts a clip on the track, or changes its place when `region` is not null.
// `place`: start and length in the recording, then in the song, in seconds.
// It goes with its modification.
MyDAWARARegion* MyDAWARAPlaceRegion(
    MyDAWARARegion* region, MyDAWARAModification* modification, MyDAWARATrack* track, const double* place, const char* name);

// Null when the plug-in has no window.
MyDAWARAEditor* MyDAWARAOpenEditor(MyDAWARADocument* document, double sampleRate);
// An NSView, the editor's own.
void* MyDAWARAEditorView(MyDAWARAEditor* editor);
// Shows a clip of the track, whose held notes are heard from then on. Null:
// before the track is removed.
void MyDAWARAEditorShow(MyDAWARAEditor* editor, MyDAWARATrack* track, MyDAWARARegion* region);
// Before its document. MyDAWARAEditorRender may still be called with it.
void MyDAWARACloseEditor(MyDAWARAEditor* editor);
// Audio thread. Adds the sound of a held note while the transport stands;
// `position`: of the transport, in frames. 1 when there was any.
int MyDAWARAEditorRender(MyDAWARAEditor* editor, int32_t frames, int isPlaying, double position, float* left, float* right);

#ifdef __cplusplus
}
#endif
