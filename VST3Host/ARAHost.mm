#include "ARAHost.h"

#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "ara/ARAAudioUnit.h"
#include "ara/ARAInterface.h"

using namespace ARA;

struct MyDAWARASource {
    MyDAWARADocument* document = nullptr;
    void* host = nullptr;
    std::string objectID;
    int64_t frames = 0;
    double sampleRate = 0;
    int32_t channels = 0;
    ARAAudioSourceRef ref = nullptr;
    // Set by the plug-in's reports, which arrive in MyDAWARAPoll.
    bool isAnalysing = false;
    double progress = 0;
    std::vector<MyDAWARAModification*> modifications;
};

struct MyDAWARAModification {
    MyDAWARASource* source = nullptr;
    std::string objectID;
    ARAAudioModificationRef ref = nullptr;
    std::vector<MyDAWARARenderer*> renderers;
};

struct MyDAWARARenderer {
    MyDAWARAModification* modification = nullptr;
    AudioUnit unit = nullptr;
    const ARAPlugInExtensionInstance* extension = nullptr;
    ARAPlaybackRegionRef region = nullptr;
    int64_t latency = 0;
    std::atomic<int64_t> position{0};
};

namespace {

constexpr UInt32 blockFrames = 4096;

struct Reader {
    void* host;
    int32_t channels;
    bool isDouble;
    std::vector<float> samples;
    std::vector<float*> pointers;
};

struct Archive {
    const uint8_t* bytes = nullptr;
    size_t length = 0;
    const char* archiveID = nullptr;
    std::vector<uint8_t> written;
};

template <typename Ref>
Ref hostRef(void* pointer) { return reinterpret_cast<Ref>(pointer); }

template <typename Object, typename Ref>
Object* object(Ref ref) { return reinterpret_cast<Object*>(ref); }

} // namespace

struct MyDAWARADocument {
    // The plug-in raised an exception or hangs: it is not called any more,
    // and what it holds is never freed.
    std::atomic<bool> isBroken{false};
    AudioComponent component = nullptr;
    // Kept so that the factory stays loaded; never rendered.
    AudioUnit provider = nullptr;
    const ARAFactory* factory = nullptr;
    ARADocumentControllerHostInstance host {};
    const ARADocumentControllerInterface* controller = nullptr;
    ARADocumentControllerRef ref = nullptr;
    ARAMusicalContextRef musicalContext = nullptr;
    // The regions clips are rendered from, apart from any that are shown.
    ARARegionSequenceRef renderSequence = nullptr;
    std::vector<MyDAWARASource*> sources;
    MyDAWARAOpenReader open = nullptr;
    MyDAWARARead read = nullptr;
    MyDAWARACloseReader close = nullptr;
};

namespace {

// Nothing a plug-in throws may reach Swift, which would end the app. This
// also catches Objective-C exceptions.
template <typename Result, typename Call>
Result guarded(MyDAWARADocument* document, Result fallback, Call&& call) {
    if (document->isBroken) return fallback;
    try {
        return call();
    } catch (...) {
        document->isBroken = true;
        return fallback;
    }
}

// Nor may anything of ours reach the plug-in, such as a lack of memory.
template <typename Call>
ARABool answered(Call&& call) {
    try {
        return call();
    } catch (...) {
        return kARAFalse;
    }
}

// MARK: Reading the recordings (any thread)

ARAAudioReaderHostRef ARA_CALL createReader(ARAAudioAccessControllerHostRef controller, ARAAudioSourceHostRef sourceRef, ARABool isDouble) {
    auto* document = object<MyDAWARADocument>(controller);
    auto* source = object<MyDAWARASource>(sourceRef);
    // Without a file the reader is still made: reading it then fails.
    auto* reader = new Reader {document->open(source->host), source->channels, isDouble != kARAFalse, {}, {}};
    return hostRef<ARAAudioReaderHostRef>(reader);
}

ARABool ARA_CALL readSamples(ARAAudioAccessControllerHostRef controller, ARAAudioReaderHostRef readerRef,
                             ARASamplePosition position, ARASampleCount frames, void* const buffers[]) {
    auto* document = object<MyDAWARADocument>(controller);
    auto* reader = object<Reader>(readerRef);
    return answered([&]() -> ARABool {
        const size_t count = static_cast<size_t>(std::max<ARASampleCount>(0, frames));
        reader->pointers.resize(static_cast<size_t>(reader->channels));
        if (reader->isDouble) reader->samples.resize(count * static_cast<size_t>(reader->channels));
        for (int32_t channel = 0; channel < reader->channels; ++channel) {
            reader->pointers[channel] = reader->isDouble
                ? reader->samples.data() + count * static_cast<size_t>(channel)
                : static_cast<float*>(buffers[channel]);
        }
        const bool isRead = reader->host != nullptr
            && document->read(reader->host, position, frames, reader->pointers.data()) != 0;
        for (int32_t channel = 0; channel < reader->channels; ++channel) {
            if (!isRead) std::fill_n(reader->pointers[channel], count, 0.0f);
            if (reader->isDouble) std::copy_n(reader->pointers[channel], count, static_cast<double*>(buffers[channel]));
        }
        return isRead ? kARATrue : kARAFalse;
    });
}

void ARA_CALL destroyReader(ARAAudioAccessControllerHostRef controller, ARAAudioReaderHostRef readerRef) {
    auto* reader = object<Reader>(readerRef);
    if (reader->host != nullptr) object<MyDAWARADocument>(controller)->close(reader->host);
    delete reader;
}

const ARAAudioAccessControllerInterface audioAccess {sizeof(audioAccess), createReader, readSamples, destroyReader};

// MARK: Saved states

ARASize ARA_CALL archiveSize(ARAArchivingControllerHostRef, ARAArchiveReaderHostRef reader) {
    return object<Archive>(reader)->length;
}

ARABool ARA_CALL readArchive(ARAArchivingControllerHostRef, ARAArchiveReaderHostRef reader, ARASize position, ARASize length, ARAByte buffer[]) {
    auto* archive = object<Archive>(reader);
    if (position > archive->length || length > archive->length - position) return kARAFalse;
    std::memcpy(buffer, archive->bytes + position, length);
    return kARATrue;
}

ARABool ARA_CALL writeArchive(ARAArchivingControllerHostRef, ARAArchiveWriterHostRef writer, ARASize position, ARASize length, const ARAByte buffer[]) {
    return answered([&]() -> ARABool {
            auto& bytes = object<Archive>(writer)->written;
            if (bytes.size() < position + length) bytes.resize(position + length);
            std::memcpy(bytes.data() + position, buffer, length);
            return kARATrue;
    });
}

void ARA_CALL archiveProgress(ARAArchivingControllerHostRef, float) {}

ARAPersistentID ARA_CALL archiveID(ARAArchivingControllerHostRef, ARAArchiveReaderHostRef reader) {
    return object<Archive>(reader)->archiveID;
}

const ARAArchivingControllerInterface archiving {
    sizeof(archiving), archiveSize, readArchive, writeArchive, archiveProgress, archiveProgress, archiveID};

// MARK: The song (rendering a clip does not depend on it)

const ARAContentTempoEntry tempoEntries[] = {{0.0, 0.0}, {0.5, 1.0}};
const ARAContentBarSignature barSignature {4, 4, 0.0};

ARABool ARA_CALL hasSongContent(ARAContentAccessControllerHostRef, ARAMusicalContextHostRef, ARAContentType type) {
    return type == kARAContentTypeTempoEntries || type == kARAContentTypeBarSignatures ? kARATrue : kARAFalse;
}

ARAContentGrade ARA_CALL songContentGrade(ARAContentAccessControllerHostRef, ARAMusicalContextHostRef, ARAContentType) {
    return kARAContentGradeAdjusted;
}

ARAContentReaderHostRef ARA_CALL readSongContent(ARAContentAccessControllerHostRef, ARAMusicalContextHostRef, ARAContentType type, const ARAContentTimeRange*) {
    return hostRef<ARAContentReaderHostRef>(reinterpret_cast<void*>(static_cast<intptr_t>(type)));
}

ARABool ARA_CALL hasSourceContent(ARAContentAccessControllerHostRef, ARAAudioSourceHostRef, ARAContentType) { return kARAFalse; }

ARAContentGrade ARA_CALL sourceContentGrade(ARAContentAccessControllerHostRef, ARAAudioSourceHostRef, ARAContentType) {
    return kARAContentGradeInitial;
}

ARAContentReaderHostRef ARA_CALL readSourceContent(ARAContentAccessControllerHostRef, ARAAudioSourceHostRef, ARAContentType, const ARAContentTimeRange*) {
    return nullptr;
}

bool readsTempos(ARAContentReaderHostRef reader) {
    return reinterpret_cast<intptr_t>(reader) == kARAContentTypeTempoEntries;
}

ARAInt32 ARA_CALL contentCount(ARAContentAccessControllerHostRef, ARAContentReaderHostRef reader) {
    return readsTempos(reader) ? 2 : 1;
}

const void* ARA_CALL contentEvent(ARAContentAccessControllerHostRef, ARAContentReaderHostRef reader, ARAInt32 index) {
    return readsTempos(reader) ? static_cast<const void*>(&tempoEntries[index]) : &barSignature;
}

void ARA_CALL destroyContentReader(ARAContentAccessControllerHostRef, ARAContentReaderHostRef) {}

const ARAContentAccessControllerInterface contentAccess {
    sizeof(contentAccess), hasSongContent, songContentGrade, readSongContent,
    hasSourceContent, sourceContentGrade, readSourceContent,
    contentCount, contentEvent, destroyContentReader};

// MARK: Reports from the plug-in

void ARA_CALL analysisProgress(ARAModelUpdateControllerHostRef, ARAAudioSourceHostRef sourceRef, ARAAnalysisProgressState state, float value) {
    auto* source = object<MyDAWARASource>(sourceRef);
    source->isAnalysing = state != kARAAnalysisProgressCompleted;
    source->progress = value;
}

void ARA_CALL sourceChanged(ARAModelUpdateControllerHostRef, ARAAudioSourceHostRef, const ARAContentTimeRange*, ARAContentUpdateFlags) {}
void ARA_CALL modificationChanged(ARAModelUpdateControllerHostRef, ARAAudioModificationHostRef, const ARAContentTimeRange*, ARAContentUpdateFlags) {}
void ARA_CALL regionChanged(ARAModelUpdateControllerHostRef, ARAPlaybackRegionHostRef, const ARAContentTimeRange*, ARAContentUpdateFlags) {}
void ARA_CALL documentChanged(ARAModelUpdateControllerHostRef) {}

const ARAModelUpdateControllerInterface modelUpdates {
    sizeof(modelUpdates), analysisProgress, sourceChanged, modificationChanged, regionChanged, documentChanged};

// MARK: Audio Units

// The transport as the plug-in sees it while a clip is rendered: always
// playing. With the host data, either callback or the global sample rate
// left out, Melodyne rendered silence without an error.
OSStatus transportState2(void* data, Boolean* isPlaying, Boolean* isRecording, Boolean* hasChanged,
                         Float64* position, Boolean* isCycling, Float64* cycleStart, Float64* cycleEnd) {
    const int64_t now = static_cast<MyDAWARARenderer*>(data)->position;
    if (isPlaying) *isPlaying = true;
    if (isRecording) *isRecording = false;
    if (hasChanged) *hasChanged = now == 0;
    if (position) *position = static_cast<Float64>(now);
    if (isCycling) *isCycling = false;
    if (cycleStart) *cycleStart = 0;
    if (cycleEnd) *cycleEnd = 0;
    return noErr;
}

OSStatus transportState1(void* data, Boolean* isPlaying, Boolean* hasChanged, Float64* position,
                         Boolean* isCycling, Float64* cycleStart, Float64* cycleEnd) {
    return transportState2(data, isPlaying, nullptr, hasChanged, position, isCycling, cycleStart, cycleEnd);
}

OSStatus silentInput(void*, AudioUnitRenderActionFlags*, const AudioTimeStamp*, UInt32, UInt32, AudioBufferList* buffers) {
    for (UInt32 index = 0; index < buffers->mNumberBuffers; ++index) {
        if (buffers->mBuffers[index].mData) std::memset(buffers->mBuffers[index].mData, 0, buffers->mBuffers[index].mDataByteSize);
    }
    return noErr;
}

template <typename Value>
bool set(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, const Value& value) {
    return AudioUnitSetProperty(unit, property, scope, 0, &value, sizeof(value)) == noErr;
}

const ARAFactory* factory(AudioUnit unit) {
    ARAAudioUnitFactory property {kARAAudioUnitMagic, nullptr};
    UInt32 size = sizeof(property);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_ARAFactory, kAudioUnitScope_Global, 0, &property, &size) != noErr
        || property.inOutMagicNumber != kARAAudioUnitMagic) return nullptr;
    return property.outFactory;
}

const ARAPlugInExtensionInstance* bind(AudioUnit unit, MyDAWARADocument* document, ARAPlugInInstanceRoleFlags role) {
    ARAAudioUnitPlugInExtensionBinding property {
        kARAAudioUnitMagic, document->ref, nullptr,
        kARAPlaybackRendererRole | kARAEditorRendererRole | kARAEditorViewRole, role};
    UInt32 size = sizeof(property);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_ARAPlugInExtensionBindingWithRoles, kAudioUnitScope_Global, 0, &property, &size) != noErr
        || property.inOutMagicNumber != kARAAudioUnitMagic) return nullptr;
    return property.outPlugInExtension;
}

int store(MyDAWARADocument* document, const ARAStoreObjectsFilter& filter, void* context, MyDAWARAStored stored) {
    Archive archive;
    if (document->controller->storeObjectsToArchive(document->ref, hostRef<ARAArchiveWriterHostRef>(&archive), &filter) == kARAFalse
        || archive.written.empty()) return 0;
    stored(context, archive.written.data(), static_cast<int64_t>(archive.written.size()));
    return 1;
}

int restore(MyDAWARADocument* document, const ARARestoreObjectsFilter& filter, const void* bytes, int64_t length, const char* savedFormat) {
    if (length <= 0) return 0;
    Archive archive;
    archive.bytes = static_cast<const uint8_t*>(bytes);
    archive.length = static_cast<size_t>(length);
    archive.archiveID = savedFormat;
    document->controller->beginEditing(document->ref);
    const ARABool isDone = document->controller->restoreObjectsFromArchive(document->ref, hostRef<ARAArchiveReaderHostRef>(&archive), &filter);
    document->controller->endEditing(document->ref);
    return isDone != kARAFalse ? 1 : 0;
}

template <typename Object>
void erase(std::vector<Object*>& objects, Object* entry) {
    objects.erase(std::remove(objects.begin(), objects.end(), entry), objects.end());
}

} // namespace

// MARK: Document

MyDAWARADocument* MyDAWARAOpenDocument(uint32_t type, uint32_t subtype, uint32_t manufacturer,
                                       MyDAWARAOpenReader open, MyDAWARARead read, MyDAWARACloseReader close) {
    auto* document = new MyDAWARADocument;
    // After an exception the plug-in may still hold on to the document.
    return guarded(document, static_cast<MyDAWARADocument*>(nullptr), [&]() -> MyDAWARADocument* {
        const AudioComponentDescription description {type, subtype, manufacturer, 0, 0};
        document->component = AudioComponentFindNext(nullptr, &description);
        if (document->component == nullptr || AudioComponentInstanceNew(document->component, &document->provider) != noErr) {
            delete document;
            return nullptr;
        }
        document->factory = factory(document->provider);
        if (document->factory == nullptr
            || document->factory->highestSupportedApiGeneration < kARAAPIGeneration_2_0_Final
            || document->factory->lowestSupportedApiGeneration > kARAAPIGeneration_2_3_Final) {
            AudioComponentInstanceDispose(document->provider);
            delete document;
            return nullptr;
        }
        document->open = open;
        document->read = read;
        document->close = close;

        static ARAAssertFunction noAssert = nullptr;
        const ARAInterfaceConfiguration configuration {
            sizeof(configuration), std::min<ARAAPIGeneration>(document->factory->highestSupportedApiGeneration, kARAAPIGeneration_2_3_Final), &noAssert};
        document->factory->initializeARAWithConfiguration(&configuration);

        document->host = {sizeof(ARADocumentControllerHostInstance),
            hostRef<ARAAudioAccessControllerHostRef>(document), &audioAccess,
            hostRef<ARAArchivingControllerHostRef>(document), &archiving,
            hostRef<ARAContentAccessControllerHostRef>(document), &contentAccess,
            hostRef<ARAModelUpdateControllerHostRef>(document), &modelUpdates,
            nullptr, nullptr};
        const ARADocumentProperties properties {sizeof(properties), "MyDAW"};
        const auto* instance = document->factory->createDocumentControllerWithDocument(&document->host, &properties);
        if (instance == nullptr) {
            document->factory->uninitializeARA();
            AudioComponentInstanceDispose(document->provider);
            delete document;
            return nullptr;
        }
        document->controller = instance->documentControllerInterface;
        document->ref = instance->documentControllerRef;

        document->controller->beginEditing(document->ref);
        const ARAMusicalContextProperties song {sizeof(song), nullptr, 0, nullptr};
        document->musicalContext = document->controller->createMusicalContext(
            document->ref, hostRef<ARAMusicalContextHostRef>(document), &song);
        const ARARegionSequenceProperties sequence {sizeof(sequence), nullptr, 0, document->musicalContext, nullptr};
        document->renderSequence = document->controller->createRegionSequence(
            document->ref, hostRef<ARARegionSequenceHostRef>(document), &sequence);
        document->controller->endEditing(document->ref);
        return document;
    });
}

int MyDAWARACloseDocument(MyDAWARADocument* document) {
    return guarded(document, 0, [&]() -> int {
        while (!document->sources.empty() && !document->isBroken) MyDAWARARemoveSource(document->sources.back());
        if (document->isBroken) return 0;
        document->controller->beginEditing(document->ref);
        document->controller->destroyRegionSequence(document->ref, document->renderSequence);
        document->controller->destroyMusicalContext(document->ref, document->musicalContext);
        document->controller->endEditing(document->ref);
        document->controller->destroyDocumentController(document->ref);
        document->factory->uninitializeARA();
        AudioComponentInstanceDispose(document->provider);
        delete document;
        return 1;
    });
}

const char* MyDAWARAArchiveID(MyDAWARADocument* document) { return document->factory->documentArchiveID; }

int MyDAWARACanRead(MyDAWARADocument* document, const char* archiveID) {
    const auto* factory = document->factory;
    if (std::strcmp(factory->documentArchiveID, archiveID) == 0) return 1;
    for (ARASize index = 0; index < factory->compatibleDocumentArchiveIDsCount; ++index) {
        if (std::strcmp(factory->compatibleDocumentArchiveIDs[index], archiveID) == 0) return 1;
    }
    return 0;
}

void MyDAWARAPoll(MyDAWARADocument* document) {
    guarded(document, 0, [&] {
        document->controller->notifyModelUpdates(document->ref);
        return 0;
    });
}

int MyDAWARAIsLicensed(MyDAWARADocument* document) {
    return guarded(document, 0, [&]() -> int {
        const auto* controller = document->controller;
        const auto* factory = document->factory;
        // Asked about no content at all, Melodyne says no even with a license.
        if (factory->analyzeableContentTypesCount == 0
            || !ARA_IMPLEMENTS_FIELD(controller, ARADocumentControllerInterface, isLicensedForCapabilities)) return 1;
        return controller->isLicensedForCapabilities(
            document->ref, kARAFalse, factory->analyzeableContentTypesCount, factory->analyzeableContentTypes,
            kARAPlaybackTransformationNoChanges) != kARAFalse ? 1 : 0;
    });
}

void MyDAWARAAbandon(MyDAWARADocument* document) { document->isBroken = true; }
int MyDAWARAIsBroken(MyDAWARADocument* document) { return document->isBroken ? 1 : 0; }

// MARK: Recordings

MyDAWARASource* MyDAWARAAddSource(MyDAWARADocument* document, void* host, const char* name, const char* objectID,
                                  int64_t frames, double sampleRate, int32_t channels) {
    return guarded(document, static_cast<MyDAWARASource*>(nullptr), [&]() -> MyDAWARASource* {
        auto* source = new MyDAWARASource;
        source->document = document;
        source->host = host;
        source->objectID = objectID;
        source->frames = frames;
        source->sampleRate = sampleRate;
        source->channels = channels;
        const ARAAudioSourceProperties properties {
            sizeof(properties), name, source->objectID.c_str(), frames, sampleRate, channels,
            kARAFalse, kARAChannelArrangementUndefined, nullptr};
        document->controller->beginEditing(document->ref);
        source->ref = document->controller->createAudioSource(document->ref, hostRef<ARAAudioSourceHostRef>(source), &properties);
        document->controller->endEditing(document->ref);
        document->controller->enableAudioSourceSamplesAccess(document->ref, source->ref, kARATrue);
        document->sources.push_back(source);
        return source;
    });
}

void MyDAWARARemoveSource(MyDAWARASource* source) {
    guarded(source->document, 0, [&] {
        auto* document = source->document;
        while (!source->modifications.empty() && !document->isBroken) MyDAWARARemoveModification(source->modifications.back());
        if (document->isBroken) return 0;
        // Ends an analysis that is still running.
        document->controller->enableAudioSourceSamplesAccess(document->ref, source->ref, kARAFalse);
        document->controller->beginEditing(document->ref);
        document->controller->destroyAudioSource(document->ref, source->ref);
        document->controller->endEditing(document->ref);
        erase(document->sources, source);
        delete source;
        return 0;
    });
}

void MyDAWARAStartAnalysis(MyDAWARASource* source) {
    guarded(source->document, 0, [&] {
        const auto* factory = source->document->factory;
        if (factory->analyzeableContentTypesCount == 0) return 0;
        source->progress = 0;
        source->document->controller->requestAudioSourceContentAnalysis(
            source->document->ref, source->ref, factory->analyzeableContentTypesCount, factory->analyzeableContentTypes);
        return 0;
    });
}

double MyDAWARAAnalysisProgress(MyDAWARASource* source) {
    return guarded(source->document, 0.0, [&]() -> double {
        const auto* document = source->document;
        const auto* factory = document->factory;
        bool isIncomplete = source->isAnalysing;
        for (ARASize index = 0; index < factory->analyzeableContentTypesCount && !isIncomplete; ++index) {
            isIncomplete = document->controller->isAudioSourceContentAnalysisIncomplete(
                document->ref, source->ref, factory->analyzeableContentTypes[index]) != kARAFalse;
        }
        return isIncomplete ? std::min(source->progress, 0.999) : 1;
    });
}

// MARK: Edits

MyDAWARAModification* MyDAWARAAddModification(MyDAWARASource* source, const char* name, const char* objectID) {
    return guarded(source->document, static_cast<MyDAWARAModification*>(nullptr), [&]() -> MyDAWARAModification* {
        auto* document = source->document;
        auto* modification = new MyDAWARAModification;
        modification->source = source;
        modification->objectID = objectID;
        const ARAAudioModificationProperties properties {sizeof(properties), name, modification->objectID.c_str()};
        document->controller->beginEditing(document->ref);
        modification->ref = document->controller->createAudioModification(
            document->ref, source->ref, hostRef<ARAAudioModificationHostRef>(modification), &properties);
        document->controller->endEditing(document->ref);
        source->modifications.push_back(modification);
        return modification;
    });
}

void MyDAWARARemoveModification(MyDAWARAModification* modification) {
    guarded(modification->source->document, 0, [&] {
        auto* document = modification->source->document;
        while (!modification->renderers.empty() && !document->isBroken) MyDAWARAFreeRenderer(modification->renderers.back());
        if (document->isBroken) return 0;
        document->controller->beginEditing(document->ref);
        document->controller->destroyAudioModification(document->ref, modification->ref);
        document->controller->endEditing(document->ref);
        erase(modification->source->modifications, modification);
        delete modification;
        return 0;
    });
}

// MARK: Saving and restoring

int MyDAWARAStoreSource(MyDAWARASource* source, void* context, MyDAWARAStored stored) {
    return guarded(source->document, 0, [&]() -> int {
        const ARAStoreObjectsFilter filter {sizeof(filter), kARAFalse, 1, &source->ref, 0, nullptr};
        return store(source->document, filter, context, stored);
    });
}

int MyDAWARARestoreSource(MyDAWARASource* source, const void* bytes, int64_t length, const char* archiveID, const char* savedID) {
    return guarded(source->document, 0, [&]() -> int {
        const ARAPersistentID currentID = source->objectID.c_str();
        const ARARestoreObjectsFilter filter {sizeof(filter), kARAFalse, 1, &savedID, &currentID, 0, nullptr, nullptr};
        return restore(source->document, filter, bytes, length, archiveID);
    });
}

int MyDAWARAStoreModification(MyDAWARAModification* modification, void* context, MyDAWARAStored stored) {
    return guarded(modification->source->document, 0, [&]() -> int {
        const ARAStoreObjectsFilter filter {sizeof(filter), kARAFalse, 0, nullptr, 1, &modification->ref};
        return store(modification->source->document, filter, context, stored);
    });
}

int MyDAWARARestoreModification(MyDAWARAModification* modification, const void* bytes, int64_t length, const char* archiveID, const char* savedID) {
    return guarded(modification->source->document, 0, [&]() -> int {
        const ARAPersistentID currentID = modification->objectID.c_str();
        const ARARestoreObjectsFilter filter {sizeof(filter), kARAFalse, 0, nullptr, nullptr, 1, &savedID, &currentID};
        return restore(modification->source->document, filter, bytes, length, archiveID);
    });
}

// MARK: Rendering

MyDAWARARenderer* MyDAWARAMakeRenderer(MyDAWARAModification* modification, double start, double duration) {
    return guarded(modification->source->document, static_cast<MyDAWARARenderer*>(nullptr), [&]() -> MyDAWARARenderer* {
        auto* source = modification->source;
        auto* document = source->document;
        auto* renderer = new MyDAWARARenderer;
        renderer->modification = modification;

        ARAPlaybackRegionProperties properties {};
        properties.structSize = sizeof(properties);
        properties.transformationFlags = kARAPlaybackTransformationNoChanges;
        properties.startInModificationTime = start;
        properties.durationInModificationTime = duration;
        properties.startInPlaybackTime = 0;
        properties.durationInPlaybackTime = duration;
        properties.regionSequenceRef = document->renderSequence;
        document->controller->beginEditing(document->ref);
        renderer->region = document->controller->createPlaybackRegion(
            document->ref, modification->ref, hostRef<ARAPlaybackRegionHostRef>(renderer), &properties);
        document->controller->endEditing(document->ref);
        modification->renderers.push_back(renderer);

        // The role is given before anything else is set.
        bool isReady = AudioComponentInstanceNew(document->component, &renderer->unit) == noErr;
        if (isReady) renderer->extension = bind(renderer->unit, document, kARAPlaybackRendererRole);
        isReady = isReady && renderer->extension != nullptr && renderer->extension->playbackRendererInterface != nullptr;
        if (isReady) {
            renderer->extension->playbackRendererInterface->addPlaybackRegion(renderer->extension->playbackRendererRef, renderer->region);
            AudioUnit unit = renderer->unit;
            const AudioStreamBasicDescription format {
                source->sampleRate, kAudioFormatLinearPCM,
                static_cast<AudioFormatFlags>(kAudioFormatFlagsNativeFloatPacked) | kAudioFormatFlagIsNonInterleaved,
                4, 1, 4, static_cast<UInt32>(source->channels), 32, 0};
            set<Float64>(unit, kAudioUnitProperty_SampleRate, kAudioUnitScope_Global, source->sampleRate);
            isReady = set(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, format)
                && set(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, format)
                && set(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, blockFrames);
            set<UInt32>(unit, kAudioUnitProperty_OfflineRender, kAudioUnitScope_Global, 1);
            set(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, AURenderCallbackStruct {silentInput, nullptr});
            set(unit, kAudioUnitProperty_HostCallbacks, kAudioUnitScope_Global,
                HostCallbackInfo {renderer, nullptr, nullptr, transportState1, transportState2});
            isReady = isReady && AudioUnitInitialize(unit) == noErr;
            Float64 latency = 0;
            UInt32 size = sizeof(latency);
            if (isReady && AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency, &size) == noErr
                && latency > 0 && latency < 60) {
                renderer->latency = static_cast<int64_t>(latency * source->sampleRate + 0.5);
            }
        }
        if (!isReady) {
            MyDAWARAFreeRenderer(renderer);
            return nullptr;
        }
        return renderer;
    });
}

void MyDAWARAFreeRenderer(MyDAWARARenderer* renderer) {
    guarded(renderer->modification->source->document, 0, [&] {
        auto* document = renderer->modification->source->document;
        if (renderer->unit != nullptr) {
            AudioUnitUninitialize(renderer->unit);
            if (renderer->extension != nullptr && renderer->extension->playbackRendererInterface != nullptr) {
                renderer->extension->playbackRendererInterface->removePlaybackRegion(renderer->extension->playbackRendererRef, renderer->region);
            }
            AudioComponentInstanceDispose(renderer->unit);
        }
        document->controller->beginEditing(document->ref);
        document->controller->destroyPlaybackRegion(document->ref, renderer->region);
        document->controller->endEditing(document->ref);
        erase(renderer->modification->renderers, renderer);
        delete renderer;
        return 0;
    });
}

int MyDAWARARender(MyDAWARARenderer* renderer, int64_t frames, void* context, MyDAWARAWrite write) {
    return guarded(renderer->modification->source->document, 0, [&]() -> int {
        const UInt32 channels = static_cast<UInt32>(renderer->modification->source->channels);
        std::vector<std::vector<float>> samples(channels, std::vector<float>(blockFrames));
        std::vector<const float*> output(channels);
        std::vector<uint8_t> storage(offsetof(AudioBufferList, mBuffers) + channels * sizeof(AudioBuffer));
        auto* buffers = reinterpret_cast<AudioBufferList*>(storage.data());

        // From the start to the end without a gap: the phase after an edit
        // depends on where the rendering began.
        const int64_t end = frames + renderer->latency;
        for (int64_t position = 0; position < end; position += blockFrames) {
            const UInt32 count = static_cast<UInt32>(std::min<int64_t>(blockFrames, end - position));
            renderer->position = position;
            buffers->mNumberBuffers = channels;
            for (UInt32 channel = 0; channel < channels; ++channel) {
                buffers->mBuffers[channel] = {1, count * 4, samples[channel].data()};
            }
            AudioTimeStamp time {};
            time.mSampleTime = static_cast<Float64>(position);
            time.mFlags = kAudioTimeStampSampleTimeValid;
            AudioUnitRenderActionFlags flags = 0;
            if (AudioUnitRender(renderer->unit, &flags, &time, 0, count, buffers) != noErr) return 0;
            const int64_t skipped = std::min<int64_t>(count, std::max<int64_t>(0, renderer->latency - position));
            if (skipped == count) continue;
            for (UInt32 channel = 0; channel < channels; ++channel) {
                output[channel] = static_cast<const float*>(buffers->mBuffers[channel].mData) + skipped;
            }
            if (write(context, output.data(), static_cast<int32_t>(count - skipped)) == 0) return 0;
        }
        return 1;
    });
}
