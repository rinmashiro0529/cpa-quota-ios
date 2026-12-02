import SwiftUI
import TranslationUIProvider

@available(iOS 18.4, *)
@main
struct CPAQuotaTranslationExtension: TranslationUIProviderExtension {
    var body: some TranslationUIProviderExtensionScene {
        TranslationUIProviderSelectedTextScene { context in
            TranslationSheetView(context: context)
        }
    }
}
