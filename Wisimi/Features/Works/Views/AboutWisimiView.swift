import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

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

struct AboutWisimiView: View {
    @Environment(\.dismiss) private var dismiss
    private let metadata: WisimiAppMetadata

    init(metadata: WisimiAppMetadata = WisimiAppMetadata()) {
        self.metadata = metadata
    }

    var body: some View {
        NavigationStack {
            Form {
                headerSection
                projectSection
            }
            .navigationTitle("关于 Wisimi")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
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
