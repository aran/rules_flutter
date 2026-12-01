import FlutterMacOS

/// The macOS library of `replaced_plugin`, in place of the one rules_flutter
/// would generate: answers every call on the `replaced_plugin` channel.
public class ReplacedPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "replaced_plugin", binaryMessenger: registrar.messenger)
    registrar.addMethodCallDelegate(ReplacedPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    result("macos replacement")
  }
}
