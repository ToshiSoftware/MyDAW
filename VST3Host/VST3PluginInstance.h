#pragma once

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MyDAWVST3Instance MyDAWVST3Instance;

MyDAWVST3Instance* MyDAWVST3Create(
    const char* bundlePath,
    const char* pluginUID,
    double sampleRate,
    int maxFrames
);

int MyDAWVST3ProcessInterleaved(
    MyDAWVST3Instance* instance,
    const float* input,
    float* output,
    int frames,
    int channels
);

/// Real-time safe: no allocation, no copies. Output buffers must not alias
/// the inputs. frames must be <= the instance's maxFrames.
int MyDAWVST3ProcessStereo(
    MyDAWVST3Instance* instance,
    const float* inputLeft,
    const float* inputRight,
    float* outputLeft,
    float* outputRight,
    int frames
);

// 0 on success. Not while the instance is processing.
int MyDAWVST3SetOffline(MyDAWVST3Instance* instance, int offline);
int MyDAWVST3GetLatencySamples(const MyDAWVST3Instance* instance);

int MyDAWVST3GetState(
    MyDAWVST3Instance* instance,
    void** data,
    int* size
);

int MyDAWVST3SetState(
    MyDAWVST3Instance* instance,
    const void* data,
    int size
);

int MyDAWVST3AttachEditor(
    MyDAWVST3Instance* instance,
    void* parentView,
    int* width,
    int* height
);

/// attached() 後にプラグインが確定した実際のサイズを取得する。
/// attached() を呼んだ後、プラグインによっては resizeView() で
/// サイズを更新するものがあるため、このAPIで再取得する。
int MyDAWVST3GetEditorSize(
    MyDAWVST3Instance* instance,
    int* width,
    int* height
);

/// attached() 後にプラグインが resizeView() を呼んできたとき、
/// Swift 側のウィンドウを更新するためのコールバックを登録する。
/// context は Swift の Unmanaged ポインタなど任意の値を渡せる。
typedef void (*MyDAWVST3ResizeCallback)(void* context, int width, int height);
void MyDAWVST3SetResizeCallback(
    MyDAWVST3Instance* instance,
    MyDAWVST3ResizeCallback callback,
    void* context
);

void MyDAWVST3RemoveEditor(MyDAWVST3Instance* instance);

/// Parameters (for external control). Call on the main thread.
int MyDAWVST3GetParameterCount(MyDAWVST3Instance* instance);
/// title / units: UTF-8, NUL-terminated, cut to the buffer size.
int MyDAWVST3GetParameterInfo(
    MyDAWVST3Instance* instance,
    int index,
    unsigned int* paramID,
    char* title,
    int titleSize,
    char* units,
    int unitsSize,
    int* stepCount,
    double* defaultNormalized,
    int* flags
);
double MyDAWVST3GetParamNormalized(MyDAWVST3Instance* instance, unsigned int paramID);
/// Sets the controller's value and hands it to the processor on the next block.
int MyDAWVST3SetParamNormalized(MyDAWVST3Instance* instance, unsigned int paramID, double value);
int MyDAWVST3ParamToString(MyDAWVST3Instance* instance, unsigned int paramID, double normalized, char* text, int textSize);

void MyDAWVST3FreeState(void* data);
void MyDAWVST3Destroy(MyDAWVST3Instance* instance);

#ifdef __cplusplus
}
#endif
