# Owelk for iPad

Open [ios/Owelk.xcodeproj](ios/Owelk.xcodeproj) in Xcode 16 or later and select the Owelk scheme. Choose an iPad simulator to build and run the app. For a physical device, choose your signing team.

The app uses SwiftUI, UIKit and PDFKit. The Xcode project also reads MicroTeX and TinyXML2 from [third_party](third_party). Keep that folder beside [ios](ios). You do not need the Qt iOS SDK for this version.

See the [iPad guide](ios/README.md) for build commands, tests and folder sync. The [sync fixtures](tests/data/sync) let the iPad tests read records written by the desktop app. Run desktop-side fixture generation on [macos](https://github.com/x-or-b/Owelk/tree/macos).

The original Qt port is on [ipad-qt](https://github.com/x-or-b/Owelk/tree/ipad-qt). The three branches have different file layouts. Port individual updates between them to avoid removing files from another platform.
