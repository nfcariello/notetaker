import Testing

@Suite struct EngineLinkTests {
    @Test func whisperLinks() { #expect(EngineInfo.whisperSystemInfo().contains("CPU")) }
    @Test func sherpaLinks() { #expect(EngineInfo.sherpaVersion.hasPrefix("2.0.4")) }
}
