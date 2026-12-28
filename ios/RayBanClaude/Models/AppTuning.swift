import Foundation

/// How replies reach the glasses and which microphone listens. Chosen on the PC ("app.sound" in
/// glasses.config.json), because only real glasses can show which one works.
enum SoundMethod: String, Codable, CaseIterable {
    /// Glasses microphone; a reply plays like a song, nobody listens meanwhile
    case music
    /// Glasses microphone; a reply plays like a song, the iPhone listens for "stop" meanwhile
    case musicPhoneMic
    /// Always the iPhone microphone, the glasses only play – the Bluetooth connection is never switched
    case phoneMic
    /// Everything over the phone-call connection
    case call
}

/// Settings the PC can change without a new build. The last ones received stay in place.
struct AppTuning: Codable, Equatable {
    var sound: SoundMethod = .music
    /// A shorter connection drop is not mentioned, and questions wait for the connection
    var dropGraceSeconds: Double = 20
    /// After a reply, listen this long for a follow-up without the wake word
    var followUpSeconds: Double = 8
    /// How long the app stays awake off screen while the PC cannot be reached
    var awakeMinutes: Double = 10

    /// Takes over the values the PC sent; missing or nonsensical ones keep their current value.
    func merging(_ wire: [String: Any]) -> AppTuning {
        var copy = self
        if let value = (wire["sound"] as? String).flatMap(SoundMethod.init(rawValue:)) { copy.sound = value }
        if let value = wire["drop_grace_seconds"] as? Double, value >= 0 { copy.dropGraceSeconds = value }
        if let value = wire["follow_up_seconds"] as? Double, value >= 1 { copy.followUpSeconds = value }
        if let value = wire["awake_minutes"] as? Double, value >= 0 { copy.awakeMinutes = value }
        return copy
    }

    private static let storageKey = "RayBanClaudeTuning"

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.storageKey) }
    }

    static func load() -> AppTuning {
        UserDefaults.standard.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(AppTuning.self, from: $0) } ?? AppTuning()
    }
}
