import Testing

@testable import Koro

@Test(arguments: [
    ("af_heart", "🇺🇸 👩 Heart"), ("bm_george", "🇬🇧 👨 George"),
    ("af_sarah", "🇺🇸 👩 Sarah"), ("zx_test", "👤 👤 Test"),
])
func kokoroVoiceLabelsComeFromTheID(id: String, label: String) {
    #expect(TTSService.VoiceInfo.kokoro(id: id).displayName == label)
}
