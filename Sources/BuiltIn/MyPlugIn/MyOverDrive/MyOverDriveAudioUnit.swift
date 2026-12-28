import AudioToolbox
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// MyOverDrive: clipping from soft to hard, bit crushing, and a mix with
/// the dry sound. Everything Audio Unit-related comes from MyFXAudioUnit.
public final class MyOverDriveAudioUnit: MyFXAudioUnit, @unchecked Sendable {
    /// 'aufx' 'MOvd' 'Toka' (app extension, tests). Inside MyDAW it is
    /// registered under MyDAW's vendor by MyPlugInCatalog.
    public override class var componentDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: MyFXFourCC("MOvd"),
            componentManufacturer: MyFXFourCC("Toka"),
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }

    public override class var displayName: String { "MyOverDrive" }

    public override class var editorSize: NSSize { NSSize(width: 300, height: 424) }

    public let overDriveKernel: OverDriveKernel

    public required init(componentDescription: AudioComponentDescription,
                         options: AudioComponentInstantiationOptions = []) throws {
        let kernel = OverDriveKernel()
        overDriveKernel = kernel
        try super.init(
            componentDescription: componentDescription,
            options: options,
            configuration: Configuration(kernel: kernel, parameters: OverDriveParameter.self,
                                         stateKey: "MyOverDriveParameters")
        )
    }

    public override func makeEditorView(model: MyFXEditorModel) -> AnyView {
        let display = OverDriveDisplayModel(kernel: overDriveKernel, isVisible: { [weak model] in
            model?.isVisible() ?? false
        })
        return AnyView(OverDriveEditorView(model: model, display: display))
    }
}
