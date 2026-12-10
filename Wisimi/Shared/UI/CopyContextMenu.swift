import SwiftUI
#if os(iOS)
import UIKit
#endif

enum AppPasteboard {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #endif
    }

    static func readString() -> String? {
        #if os(iOS)
        UIPasteboard.general.string
        #else
        nil
        #endif
    }
}

extension View {
    func copyContextMenu(_ text: String, label: String) -> some View {
        contextMenu {
            Button {
                AppPasteboard.copy(text)
            } label: {
                Label("复制\(label)", systemImage: "doc.on.doc")
            }
        }
    }
}
