import SwiftUI
import AppKit
import MolewayAppCore

/// 页面五：关于（版本、MIT 许可、复制诊断信息、项目链接）。
struct AboutView: View {
    private static let projectURL = "https://github.com/TSnal/moleway"

    @EnvironmentObject var model: AppModel
    @ViewState private var copiedNotice = false

    private var versionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PageHeader(title: L10n.t("about.title"), subtitle: L10n.t("about.subtitle"))

                Card(padding: 18) {
                    HStack(spacing: 16) {
                        AppGlyph(size: 76)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("app.name"))
                                .font(.system(size: 20, weight: .bold))
                            Text(L10n.t("app.tagline"))
                                .font(.system(size: 12))
                                .foregroundColor(Theme.secondaryText)
                            HStack(spacing: 6) {
                                Text(L10n.t("about.version"))
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.secondaryText)
                                Text(versionText)
                                    .font(.system(size: 11, design: .monospaced))
                                Text("· \(L10n.t("about.license.short"))")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.secondaryText)
                            }
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 6) {
                            Button {
                                copyDiagnostics()
                            } label: {
                                Label(copiedNotice ? L10n.t("common.copied") : L10n.t("about.copyDiagnostics"), systemImage: "doc.on.clipboard")
                                    .font(.system(size: 12))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            Button(L10n.t("about.showOnboarding")) {
                                model.showOnboardingAgain()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                Card(padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        sectionLabel("about.section.links")
                        HStack(spacing: 10) {
                            linkButton(
                                title: L10n.t("about.link.homepage"),
                                symbol: "house.fill",
                                url: Self.projectURL
                            )
                            linkButton(
                                title: L10n.t("about.link.releases"),
                                symbol: "arrow.down.circle.fill",
                                url: Self.projectURL + "/releases"
                            )
                            linkButton(
                                title: L10n.t("about.link.feedback"),
                                symbol: "exclamationmark.bubble.fill",
                                url: Self.projectURL + "/issues"
                            )
                        }
                    }
                }

                Card(padding: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionLabel("about.section.license")
                        Text(L10n.t("about.license.copyright"))
                            .font(.system(size: 11))
                            .foregroundColor(Theme.secondaryText)
                        ScrollView {
                            Text(Self.mitLicenseText)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Color.primary.opacity(0.85))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 190)
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Theme.secondaryText.opacity(0.07))
                        )
                    }
                }

                Card(padding: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        sectionLabel("about.section.diagnostics")
                        Text(L10n.t("about.diagnostics.hint"))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.secondaryText)
                        Text(model.diagnosticsText(includeSSHVersion: false))
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Theme.secondaryText.opacity(0.07))
                            )
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 42)
            .padding(.bottom, 28)
        }
    }

    private func sectionLabel(_ key: String) -> some View {
        Text(L10n.t(key))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Theme.secondaryText)
    }

    private func linkButton(title: String, symbol: String, url: String) -> some View {
        Button {
            if let target = URL(string: url) {
                OpenActionHandler.openURL(target)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                Text(title)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.accentBlue.opacity(0.10))
            )
        }
        .buttonStyle(.plain)
    }

    private func copyDiagnostics() {
        let text = model.diagnosticsText(includeSSHVersion: true)
        OpenActionHandler.copyToPasteboard(text)
        copiedNotice = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run { copiedNotice = false }
        }
    }

    private static let mitLicenseText = """
    MIT License

    Copyright (c) 2026 Moleway contributors

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
    """
}
