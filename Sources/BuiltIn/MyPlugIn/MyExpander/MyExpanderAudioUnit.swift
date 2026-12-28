import AudioToolbox
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// MyExpander: turns quiet sound down further (a noise gate at its extreme).
/// Everything Audio Unit-related comes from MyFXAudioUnit.
public final class MyExpanderAudioUnit: MyFXAudioUnit, @unchecked Sendable {
    /// 'aufx' 'MExp' 'Toka' (app extension, tests). Inside MyDAW it is
    /// registered under MyDAW's vendor by MyPlugInCatalog.
    public override class var componentDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: MyFXFourCC("MExp"),
            componentManufacturer: MyFXFourCC("Toka"),
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }

    public override class var displayName: String { "MyExpander" }

    public override class var editorSize: NSSize { NSSize(width: 300, height: 402) }

    public let expanderKernel: ExpanderKernel

    public required init(componentDescription: AudioComponentDescription,
                         options: AudioComponentInstantiationOptions = []) throws {
        let kernel = ExpanderKernel()
        expanderKernel = kernel
        try super.init(
            componentDescription: componentDescription,
            options: options,
            configuration: Configuration(kernel: kernel, parameters: ExpanderParameter.self,
                                         stateKey: "MyExpanderParameters")
        )
    }

    public override func makeEditorView(model: MyFXEditorModel) -> AnyView {
        let display = ExpanderDisplayModel(kernel: expanderKernel, isVisible: { [weak model] in
            model?.isVisible() ?? false
        })
        return AnyView(ExpanderEditorView(model: model, display: display))
    }
}
