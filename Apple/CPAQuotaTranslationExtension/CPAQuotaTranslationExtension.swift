import ExtensionKit
import SwiftUI
import TranslationUIProvider

/// Bridges `TranslationUIProviderContext` across Apple's `@preconcurrency`
/// scene builder closure into SwiftUI's `@MainActor` view initializer.
@available(iOS 18.4, *)
struct TranslationContextBox: @unchecked Sendable {
    let context: any TranslationUIProviderContext
}

@available(iOS 18.4, *)
@main
struct CPAQuotaTranslationExtension: TranslationUIProviderExtension {
    var body: some TranslationUIProviderExtensionScene {
        TranslationUIProviderSelectedTextScene { context in
            TranslationSheetView(contextBox: TranslationContextBox(context: context))
        }
    }
}
