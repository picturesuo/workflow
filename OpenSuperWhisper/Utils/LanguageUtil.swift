import Foundation

class LanguageUtil {
    static let parakeetV2Languages = ["en"]

    static let parakeetV3Languages = [
        "en", "de", "es", "ru", "fr", "pt", "pl", "nl", "sv", "it", "fi",
        "bg", "hr", "cs", "da", "el", "et", "hu", "lv", "lt", "mt", "ro", "sk", "sl", "uk",
    ]

    static let languageNames = [
        "en": "English",
        "de": "German",
        "es": "Spanish",
        "ru": "Russian",
        "fr": "French",
        "pt": "Portuguese",
        "pl": "Polish",
        "nl": "Dutch",
        "sv": "Swedish",
        "it": "Italian",
        "fi": "Finnish",
        "bg": "Bulgarian",
        "hr": "Croatian",
        "cs": "Czech",
        "da": "Danish",
        "el": "Greek",
        "et": "Estonian",
        "hu": "Hungarian",
        "lv": "Latvian",
        "lt": "Lithuanian",
        "mt": "Maltese",
        "ro": "Romanian",
        "sk": "Slovak",
        "sl": "Slovenian",
        "uk": "Ukrainian",
    ]

    /// The language used when the chosen one is not among the model's.
    static let fallbackLanguage = "en"

    static func supportedLanguages(fluidAudioModelVersion: String) -> [String] {
        fluidAudioModelVersion == "v2" ? parakeetV2Languages : parakeetV3Languages
    }

    static func getSystemLanguage() -> String {
        let preferred = Locale.preferredLanguages.first?.prefix(2).lowercased() ?? fallbackLanguage
        return parakeetV3Languages.contains(preferred) ? preferred : fallbackLanguage
    }
}
