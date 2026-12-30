import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var screenSecurityChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Lets the app react when a notification is tapped
    UNUserNotificationCenter.current().delegate = self
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // With scenes, the window does not exist yet in didFinishLaunching, so the
    // channel is set up here, where the engine is ready.
    setupScreenSecurityChannel(messenger: engineBridge.applicationRegistrar.messenger())
  }

  private func setupScreenSecurityChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "mndo/screen_security", binaryMessenger: messenger)
    screenSecurityChannel = channel

    channel.setMethodCallHandler { (call: FlutterMethodCall, result: @escaping FlutterResult) in
      if call.method == "setScreenSecurity" {
        // iOS can report screenshots but has no API to block them.
        result(false)
      } else if call.method == "isScreenCaptureSupported" {
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    NotificationCenter.default.addObserver(
      forName: UIApplication.userDidTakeScreenshotNotification,
      object: nil,
      queue: .main
    ) { [weak channel] _ in
      channel?.invokeMethod("onScreenshotDetected", arguments: nil)
    }
  }
}
