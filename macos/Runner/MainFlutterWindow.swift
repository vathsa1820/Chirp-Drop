import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    AppleAudioPlugin.register(with: flutterViewController.registrar(forPlugin: "AppleAudioPlugin"))
    AppleKeychainPlugin.register(with: flutterViewController.registrar(forPlugin: "AppleKeychainPlugin"))
    AppleFilesPlugin.register(with: flutterViewController.registrar(forPlugin: "AppleFilesPlugin"))
    _ = chirpdrop_ggwave_symbol_table

    super.awakeFromNib()
  }
}
