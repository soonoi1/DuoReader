import SwiftUI

struct ReaderSettingsSheet: View {
    @Bindable var settings: ReaderSettings
    let isInnerDisplay: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                // Page Turn Mode Section (NEW!)
                Section {
                    Picker("翻页模式", selection: $settings.pageTurnMode) {
                        ForEach(PageTurnMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Label(settings.pageTurnMode.subtitle, systemImage: settings.pageTurnMode.iconName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("翻页动画与方式")
                }

                // Display-aware typography section
                Section {
                    HStack {
                        Image(systemName: isInnerDisplay ? "book.pages" : "iphone")
                            .foregroundStyle(settings.theme.accentColor)
                        Text(isInnerDisplay ? "当前调节：iPhone Duo 展开内屏 (7.6\")" : "当前调节：外屏全幅 (5.4\")")
                            .font(.subheadline.weight(.medium))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("字号")
                            Spacer()
                            Text(String(format: "%.1f pt", isInnerDisplay ? settings.innerFontSize : settings.outerFontSize))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: isInnerDisplay ? $settings.innerFontSize : $settings.outerFontSize,
                            in: 14...30,
                            step: 0.5
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("行距")
                            Spacer()
                            Text(String(format: "%.0f pt", isInnerDisplay ? settings.innerLineSpacing : settings.outerLineSpacing))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: isInnerDisplay ? $settings.innerLineSpacing : $settings.outerLineSpacing,
                            in: 4...22,
                            step: 1
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("段间距")
                            Spacer()
                            Text(String(format: "%.0f pt", settings.paragraphSpacing))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $settings.paragraphSpacing, in: 4...24, step: 2)
                    }
                } header: {
                    Text("内外屏独立排版记忆")
                } footer: {
                    Text("外屏已启用无状态栏全幅排版，完整释放右侧空间；内外屏分别独立记住字号与行距。")
                }

                // Paper Themes
                Section("纸张与主题") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(ReaderTheme.allCases) { theme in
                                Button {
                                    settings.theme = theme
                                } label: {
                                    VStack(spacing: 6) {
                                        RoundedRectangle(cornerRadius: 12)
                                            .fill(theme.backgroundColor)
                                            .frame(width: 58, height: 42)
                                            .overlay {
                                                Text("文")
                                                    .font(.system(size: 18, weight: .medium, design: .serif))
                                                    .foregroundStyle(theme.textColor)
                                            }
                                            .overlay {
                                                RoundedRectangle(cornerRadius: 12)
                                                    .stroke(
                                                        settings.theme == theme ? theme.accentColor : Color.secondary.opacity(0.3),
                                                        lineWidth: settings.theme == theme ? 2.5 : 1
                                                    )
                                            }
                                        Text(theme.rawValue)
                                            .font(.caption)
                                            .foregroundStyle(settings.theme == theme ? theme.accentColor : .primary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    Picker("字体", selection: $settings.fontFamily) {
                        ForEach(ReaderFontFamily.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("繁简显示", selection: $settings.scriptMode) {
                        ForEach(ChineseScriptMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                // iPhone Duo Adaptation
                Section {
                    Picker("双屏布局", selection: $settings.duoLayoutPreference) {
                        ForEach(DuoLayoutPreference.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    Text(settings.duoLayoutPreference.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("折痕中缝纸书脊阴影", isOn: $settings.showBookSpineShadow)
                    Toggle("横向半折自动切为桌面听书台", isOn: $settings.enableTabletopAudioDeck)
                    Toggle("段落首行两字缩进", isOn: $settings.firstLineIndent)
                    Toggle("阅读时屏幕常亮", isOn: $settings.keepScreenAwake)
                } header: {
                    Text("iPhone Duo 折叠屏专属适配")
                }
            }
            .navigationTitle("翻页与排版设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
