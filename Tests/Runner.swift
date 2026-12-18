import Testing

// Entry point for the swiftc-built test binary (scripts/test.sh): Swift Testing's
// own runner, the one SwiftPM generates for `swift test`.
@main struct Runner {
    static func main() async {
        await Testing.__swiftPMEntryPoint() as Never
    }
}
