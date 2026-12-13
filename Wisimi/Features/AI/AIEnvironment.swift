import SwiftUI
import WisimiCore

@MainActor
private struct AIProviderAccountStoreKey: EnvironmentKey {
    static var defaultValue: AIProviderAccountStore { .shared }
}

private struct AIModelCatalogServiceKey: EnvironmentKey {
    static let defaultValue: AIModelCatalogService = .shared
}

@MainActor
private struct AISubtitlePreferencesKey: EnvironmentKey {
    static var defaultValue: AISubtitlePreferences { .shared }
}

extension EnvironmentValues {
    var aiProviderAccountStore: AIProviderAccountStore {
        get { self[AIProviderAccountStoreKey.self] }
        set { self[AIProviderAccountStoreKey.self] = newValue }
    }

    var aiModelCatalogService: AIModelCatalogService {
        get { self[AIModelCatalogServiceKey.self] }
        set { self[AIModelCatalogServiceKey.self] = newValue }
    }

    var aiSubtitlePreferences: AISubtitlePreferences {
        get { self[AISubtitlePreferencesKey.self] }
        set { self[AISubtitlePreferencesKey.self] = newValue }
    }
}
