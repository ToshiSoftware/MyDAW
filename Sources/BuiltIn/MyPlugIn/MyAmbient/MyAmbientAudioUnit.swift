import AudioToolbox
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// MyAmbient: adds the sound of a recording room to a dry source.
/// Everything Audio Unit-related comes from MyFXAudioUnit.
public final class MyAmbientAudioUnit: MyFXAudioUnit, @unchecked Sendable {
    /// 'aufx' 'MAmb' 'Toka' (app extension, tests). Inside MyDAW it is
    /// registered under MyDAW's vendor by MyPlugInCatalog.
    public override class var componentDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: MyFXFourCC("MAmb"),
            componentManufacturer: MyFXFourCC("Toka"),
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }

    public override class var displayName: String { "MyAmbient" }

    public override class var editorSize: NSSize { NSSize(width: 300, height: AmbientEditorView.height) }

    public required init(componentDescription: AudioComponentDescription,
                         options: AudioComponentInstantiationOptions = []) throws {
        try super.init(
            componentDescription: componentDescription,
            options: options,
            configuration: Configuration(kernel: AmbientKernel(), parameters: AmbientParameter.self,
                                         stateKey: "MyAmbientParameters")
        )
    }

    public override func makeEditorView(model: MyFXEditorModel) -> AnyView {
        AnyView(AmbientEditorView(model: model))
    }
}
