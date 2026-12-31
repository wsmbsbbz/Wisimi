import SwiftUI

struct PagedWorksContent<EmptyContent: View>: View {
    let works: [WorkPresentation]
    let pagination: WorksPagination?
    let currentPage: Int
    let isLoading: Bool
    let errorMessage: String?
    let loadingTitle: String
    let onRetry: () async -> Void
    let onPageChanged: (Int) async -> Void
    let onSelect: (WorkReference) -> Void
    var onSearchQuery: ((String) -> Void)?
    var selectsCatalogCover = false
    @ViewBuilder let emptyContent: () -> EmptyContent

    var body: some View {
        if isLoading && works.isEmpty {
            ProgressView(loadingTitle)
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        } else if let errorMessage, works.isEmpty {
            RetryView(message: errorMessage, retry: onRetry)
        } else if works.isEmpty {
            emptyContent()
        } else {
            VStack(spacing: 18) {
                if let errorMessage {
                    InlineRetryView(message: errorMessage) {
                        Task { await onRetry() }
                    }
                }
                MasonryGrid(
                    works: works,
                    onSelect: onSelect,
                    onSearchQuery: onSearchQuery,
                    selectsCatalogCover: selectsCatalogCover
                )
                .opacity(isLoading ? 0.65 : 1)
                PaginationControls(
                    currentPage: currentPage,
                    totalPages: pagination?.totalPages,
                    isLoading: isLoading
                ) { page in
                    Task { await onPageChanged(page) }
                }
            }
        }
    }
}
