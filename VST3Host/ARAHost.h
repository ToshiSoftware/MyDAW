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

#ifdef __cplusplus
}
#endif
