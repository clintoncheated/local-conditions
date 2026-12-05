# Local Conditions for iPhone

This native SwiftUI app targets iOS 17 or later. It includes live conditions, Swift Charts history, National Weather Service alerts, metric units, and a ’90s broadcast design.

Open the Xcode project at ios/LocalConditions.xcodeproj. Choose a simulator and build. To run it on a physical iPhone or submit a build, set an Apple Development Team under Signing & Capabilities and register a unique bundle identifier. The project uses app.localconditions.ios as a placeholder.

The app opens Local Conditions sign-in in an Apple authentication session and links to the existing hosted station account. The iPhone saves a revocable session in Keychain. You can disconnect a station, sign out, or delete Local Conditions data in Settings. The shared Ambient Weather developer key remains on the server.

Before TestFlight or App Store submission, test sign-in and station connection on a physical device. Add the app record, screenshots, privacy disclosures and policy URL, and reviewer test access as required in App Store Connect.
