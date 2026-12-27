import SwiftUI

struct CoverImage: View {
    enum ContentMode {
        case fill
        case fit
    }

    let url: URL?
    let cornerRadius: CGFloat
    var size: CGSize?
    var contentMode: ContentMode = .fill
    var onImageLoaded: ((URL, UIImage) -> Void)?
    @State private var localImage: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        Group {
            if let url, url.isFileURL {
                if loadedURL != url {
                    ProgressView()
                } else if let localImage {
                    artwork(Image(uiImage: localImage))
                } else {
                    placeholder
                }
            } else if let url {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image): artwork(image)
                    case .failure: placeholder
                    default: ProgressView()
                    }
                }
            } else {
                placeholder
            }
        }
        .task(id: url) {
            guard let url, url.isFileURL else {
                localImage = nil
                loadedURL = nil
                return
            }
            let data = try? await Data.load(from: url)
            guard !Task.isCancelled else { return }
            let image = data.flatMap { UIImage(data: $0) }
            localImage = image
            loadedURL = url
            if let image {
                onImageLoaded?(url, image)
            }
        }
        .frame(width: size?.width, height: size?.height)
        .frame(maxWidth: size == nil ? .infinity : nil, maxHeight: size == nil ? .infinity : nil)
        .background(.quaternary)
        .clipShape(.rect(cornerRadius: cornerRadius))
        .clipped()
    }

    private var placeholderFont: Font {
        if let size, min(size.width, size.height) < 60 {
            return .title3
        }
        return .largeTitle
    }

    private var placeholder: some View {
        Image(systemName: "photo")
            .font(placeholderFont)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(true)
    }

    private func artwork(_ image: Image) -> some View {
        image.resizable().aspectRatio(contentMode: contentMode == .fill ? .fill : .fit)
    }
}
