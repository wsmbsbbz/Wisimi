import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import WisimiCore

struct WisimiAppMetadata: Equatable, Sendable {
    static let defaultRepositoryURLString = "https://github.com/wsmbsbbz/Wisimi"

    let name: String
    let version: String
    let build: String
    let repositoryURL: URL?

    init(
        infoDictionary: [String: Any],
        repositoryURLString: String = Self.defaultRepositoryURLString
    ) {
        let displayName = (infoDictionary["CFBundleDisplayName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleName = (infoDictionary["CFBundleName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = [displayName, bundleName]
            .compactMap { $0 }
            .first(where: { !$0.isEmpty }) ?? "Wisimi"

        let shortVersion = (infoDictionary["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.version = (shortVersion?.isEmpty == false ? shortVersion : nil) ?? "—"

        let buildVersion = (infoDictionary["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.build = (buildVersion?.isEmpty == false ? buildVersion : nil) ?? "—"

        self.repositoryURL = URL(string: repositoryURLString)
    }

    init(bundle: Bundle = .main) {
        self.init(infoDictionary: bundle.infoDictionary ?? [:])
    }

    var versionDescription: String {
        "\(version) (\(build))"
    }
}

private struct ExportedDiagnosticFile: Identifiable {
    let id = UUID()
    let url: URL
}

struct AboutWisimiView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.aiProviderAccountStore) private var accountStore
    private let metadata: WisimiAppMetadata
    private let diagnosticLogService: DiagnosticLogService

    @State private var logByteCount = 0
    @State private var isExporting = false
    @State private var exportedFile: ExportedDiagnosticFile?
    @State private var exportErrorMessage: String?

    init(
        metadata: WisimiAppMetadata = WisimiAppMetadata(),
        diagnosticLogService: DiagnosticLogService
    ) {
        self.metadata = metadata
        self.diagnosticLogService = diagnosticLogService
    }

    private var activeProviderLabel: String {
        accountStore.activeProfile.displayName
    }

    private var feedbackURL: URL? {
        DiagnosticLogService.feedbackIssueURL(
            repositoryURLString: metadata.repositoryURL?.absoluteString ?? WisimiAppMetadata.defaultRepositoryURLString,
            appName: metadata.name,
            version: metadata.version,
            build: metadata.build,
            activeProvider: activeProviderLabel
        )
    }

    private var formattedLogSize: String {
        guard logByteCount > 0 else { return "0 KB" }
        return ByteCountFormatter.string(fromByteCount: Int64(logByteCount), countStyle: .file)
    }

    var body: some View {
        NavigationStack {
            Form {
                headerSection
                projectSection
                diagnosticsSection
            }
            .navigationTitle("关于 Wisimi")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                logByteCount = await diagnosticLogService.persistedByteCount()
            }
            .sheet(item: $exportedFile) { item in
                DiagnosticShareSheet(items: [item.url])
            }
            .alert("导出失败", isPresented: Binding(
                get: { exportErrorMessage != nil },
                set: { if !$0 { exportErrorMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(exportErrorMessage ?? "")
            }
        }
    }

    private var headerSection: some View {
        Section {
            HStack(spacing: 16) {
                appIconView
                VStack(alignment: .leading, spacing: 4) {
                    Text(metadata.name)
                        .font(.title3.weight(.semibold))
                    Text("版本 \(metadata.versionDescription)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(metadata.name)，版本 \(metadata.versionDescription)")
        }
    }

    private var projectSection: some View {
        Section("项目信息") {
            Text("原生 SwiftUI iOS ASMR 播放器，支持在线浏览、本地导入、AI 双语字幕与中文实时旁白。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let repositoryURL = metadata.repositoryURL {
                Link(destination: repositoryURL) {
                    HStack {
                        Label("GitHub 仓库", systemImage: "link")
                        Spacer()
                        Text("wsmbsbbz/Wisimi")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.up.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .tint(.primary)
                .accessibilityHint("在浏览器中打开项目 GitHub 仓库")
            }
        }
    }

    private var diagnosticsSection: some View {
        Section {
            Button {
                exportLogs()
            } label: {
                HStack {
                    Label("导出排障日志", systemImage: "square.and.arrow.up")
                    Spacer()
                    if isExporting {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(isExporting)
            .accessibilityHint("生成包含环境摘要与近期关键日志的脱敏文件")

            if let feedbackURL {
                Link(destination: feedbackURL) {
                    HStack {
                        Label("提交问题反馈", systemImage: "exclamationmark.bubble")
                        Spacer()
                        Text("GitHub Issues")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.up.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .tint(.primary)
                .accessibilityHint("在浏览器中打开 GitHub Issues 并预填环境信息")
            }

            Button(role: .destructive) {
                clearLogs()
            } label: {
                HStack {
                    Label("清空本地日志", systemImage: "trash")
                        .foregroundStyle(logByteCount == 0 ? Color.secondary : Color.red)
                    Spacer()
                    Text(formattedLogSize)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .disabled(logByteCount == 0 || isExporting)
        } header: {
            Text("排障与反馈")
        } footer: {
            Text("日志仅保存于本机（上限约 512 KB），导出前自动脱敏 API Key、Token 与本地路径，不包含音频或字幕正文。")
        }
    }

    private func exportLogs() {
        guard !isExporting else { return }
        isExporting = true
        let metadata = self.metadata
        let activeProvider = self.activeProviderLabel
        Task {
            defer { isExporting = false }
            do {
                let url = try await diagnosticLogService.prepareExportFile(
                    appName: metadata.name,
                    version: metadata.version,
                    build: metadata.build,
                    activeProvider: activeProvider
                )
                exportedFile = ExportedDiagnosticFile(url: url)
                logByteCount = await diagnosticLogService.persistedByteCount()
            } catch {
                exportErrorMessage = error.localizedDescription
            }
        }
    }

    private func clearLogs() {
        Task {
            await diagnosticLogService.clearLogs()
            logByteCount = await diagnosticLogService.persistedByteCount()
        }
    }

    @ViewBuilder
    private var appIconView: some View {
        if let iconImage = Self.loadAppIcon() {
            Image(uiImage: iconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        } else {
            Image(systemName: "headphones")
                .font(.title2.weight(.medium))
                .foregroundStyle(.tint)
                .frame(width: 56, height: 56)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
    }

    private static func loadAppIcon(bundle: Bundle = .main) -> UIImage? {
        guard
            let icons = bundle.infoDictionary?["CFBundleIcons"] as? [String: Any],
            let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
            let files = primary["CFBundleIconFiles"] as? [String],
            let lastName = files.last
        else {
            return nil
        }
        return UIImage(named: lastName, in: bundle, with: nil)
    }
}

private struct DiagnosticShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
