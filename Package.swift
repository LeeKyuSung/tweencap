// swift-tools-version: 6.2
import PackageDescription

// Tweencap sends frames to OBS through Syphon.framework. scripts/build-syphon.sh builds it into build/Syphon,
// and scripts/build-app.sh copies it into the app bundle (Contents/Frameworks).
let syphonDir = Context.packageDirectory + "/build/Syphon"

let package = Package(
    name: "tweencap",
    platforms: [.macOS("26.0")],
    targets: [
        // Small wrapper that catches Objective-C exceptions thrown inside Apple's frame interpolation
        // (Swift cannot catch them).
        .target(name: "FGObjC", path: "Sources/FGObjC",
                linkerSettings: [.linkedFramework("VideoToolbox"), .linkedFramework("Metal")]),
        // Shared code: video file reading/writing, duplicate frame detection, the VideoToolbox interpolator wrapper,
        // and the in-between frame fixer.
        .target(name: "FGCore", dependencies: ["FGObjC"], path: "Sources/FGCore"),
        // The app: capture card or video file in, 60 fps window and Syphon output out
        // (scripts/build-app.sh turns it into Tweencap.app).
        .executableTarget(
            name: "Tweencap", dependencies: ["FGCore"], path: "Sources/Tweencap",
            swiftSettings: [.unsafeFlags(["-F", syphonDir])],
            linkerSettings: [.unsafeFlags(["-F", syphonDir, "-framework", "Syphon",
                                           "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
    ],
    swiftLanguageModes: [.v5]
)
