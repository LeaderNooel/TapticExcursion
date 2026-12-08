import SwiftUI

@main
struct TapticExcursionApp: App {
    private let controller = TapticExcursionController()

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(controller: controller)
        } label: {
            Label {
                Text("Taptic Excursion")
            } icon: {
                Image(systemName: menuBarSymbolName)
            }
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarSymbolName: String {
        if controller.isPlayingTestGlide {
            return "waveform.circle.fill"
        }
        if controller.isEnabled {
            switch controller.audioState {
            case .active:
                return "waveform.circle.fill"
            case .permissionDenied, .error:
                return "waveform.badge.exclamationmark"
            default:
                return "waveform.path"
            }
        }
        return "waveform.path"
    }
}
