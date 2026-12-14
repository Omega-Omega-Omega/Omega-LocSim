import SwiftUI
import UIKit
import Foundation
@main struct OmegaLocSimPreviewApp: App {
    var body: some Scene { WindowGroup { LocationSimulationView() } }
}
// Development-only simulator harness. No device communication is attempted.
enum DeviceConnectionContext { static let targetIPAddress = "preview-only" }
enum PairingFileStore { static func prepareURL() -> URL { URL(fileURLWithPath: "/tmp/omega-preview-no-pairing") } }
enum LocationSimulationCommandQueue { static let shared = DispatchQueue(label: "preview-device-queue") }
func simulate_location(_ ip: String, _ latitude: Double, _ longitude: Double, _ path: String) -> Int32 { 0 }
func clear_simulated_location() -> Int32 { 0 }
func startTunnelInBackground() {}
final class BackgroundAudioManager { static let shared = BackgroundAudioManager(); func requestStart() {}; func requestStop() {} }
final class BackgroundLocationManager { static let shared = BackgroundLocationManager(); func requestStart() {}; func requestStop() {} }
struct SettingsView: View { var onClose: (() -> Void)? = nil; var body: some View { Text("Simulator UI preview — device setup is available in the iPhone build.").padding() } }
