import Testing

/// The test suite is an ordinary executable rather than an SPM test target.
///
/// `swift test` builds an `.xctest` bundle and hands it to the `xctest` runner, which only
/// ships with full Xcode — on a Command Line Tools install the tests would build and then
/// silently never run. Calling swift-testing's entry point ourselves means `make test`
/// works with the toolchain that is actually here.
@main
struct TestRunner {
    static func main() async {
        await Testing.__swiftPMEntryPoint() as Never
    }
}
