import SwiftUI

struct ContentView: View {
    @Bindable var vm: TurnDownViewModel

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()

            HStack(spacing: 0) {
                appListSection
                    .frame(width: 230)
                Divider()
                controlsSection
                    .frame(minWidth: 380, maxWidth: .infinity)
            }
        }
        .frame(minWidth: 640, minHeight: 560)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 12) {
            TurnDownBrandIcon(isActive: vm.isActive, isBypassed: vm.isBypassed)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("TurnDown")
                        .font(.headline)
                    statusBadge
                }
                if let app = vm.selectedApp {
                    Text("目标：\(app.name) · 引擎：\(vm.selectedModel.title)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.2), value: vm.selectedAppID)
                        .animation(.easeInOut(duration: 0.2), value: vm.selectedModel)
                } else {
                    Text("请选择一个正在播放声音的应用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if vm.isActive {
                Toggle(isOn: $vm.isBypassed.animation(.snappy(duration: 0.2))) {
                    Label("原声对比", systemImage: "ear")
                }
                .toggleStyle(.button)
                .tint(.orange)
                .help("临时关闭去 BGM 效果，对比原声")
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }

            Button {
                vm.toggleProcessing()
            } label: {
                if vm.isLoadingModel {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("加载模型...")
                    }
                    .frame(minWidth: 100)
                } else {
                    Label(
                        vm.isActive ? LocalizedStringKey("停止处理") : LocalizedStringKey("开始处理"),
                        systemImage: vm.isActive ? "stop.fill" : "play.fill"
                    )
                    .frame(minWidth: 100)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(vm.isActive ? .red : .accentColor)
            .disabled((vm.selectedApp == nil && !vm.isActive) || vm.isLoadingModel)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .animation(.snappy(duration: 0.22), value: vm.isActive)
        .animation(.snappy(duration: 0.22), value: vm.isBypassed)
        .animation(.snappy(duration: 0.22), value: vm.isLoadingModel)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if vm.isLoadingModel {
            Text("CoreML 编译中")
                .font(.caption2.bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.blue.opacity(0.18))
                .foregroundStyle(.blue)
                .clipShape(Capsule())
        } else if vm.isActive {
            Text(vm.isBypassed ? LocalizedStringKey("旁通原声") : LocalizedStringKey("实时处理中"))
                .font(.caption2.bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background((vm.isBypassed ? Color.orange : Color.green).opacity(0.18))
                .foregroundStyle(vm.isBypassed ? .orange : .green)
                .clipShape(Capsule())
        } else {
            Text("待机")
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.15))
                .foregroundStyle(.secondary)
                .clipShape(Capsule())
        }
    }

    // MARK: - Left: App Picker

    private var appListSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text("音频应用")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    vm.refreshApps()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("刷新音频应用列表")
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            TextField("搜索应用...", text: $vm.searchText)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .padding(.horizontal, 12)

            if vm.filteredApps.isEmpty {
                Spacer()
                VStack(spacing: 6) {
                    Image(systemName: "speaker.slash")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("未检测到音频进程")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("请先在 B 站或浏览器中\n播放一段视频，再点刷新")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .padding()
                Spacer()
            } else {
                List(vm.filteredApps, selection: Binding(
                    get: { vm.selectedAppID },
                    set: { newID in
                        if let app = vm.availableApps.first(where: { $0.id == newID }) {
                            withAnimation(.snappy(duration: 0.22)) {
                                vm.selectApp(app)
                            }
                        }
                    }
                )) { app in
                    let isSelected = vm.selectedAppID == app.id
                    HStack(spacing: 8) {
                        Image(nsImage: app.icon)
                            .resizable()
                            .frame(width: 22, height: 22)
                            .scaleEffect(isSelected ? 1.06 : 1.0)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(app.name)
                                .font(.callout)
                                .fontWeight(isSelected ? .medium : .regular)
                                .lineLimit(1)
                            if app.isPlayingAudio {
                                Text("正在发声")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                        }

                        Spacer()

                        if app.isPlayingAudio {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 7, height: 7)
                        }
                    }
                    .padding(.vertical, 2)
                    .animation(.snappy(duration: 0.2), value: isSelected)
                    .tag(app.id)
                }
                .listStyle(.sidebar)
                .animation(.easeInOut(duration: 0.2), value: vm.filteredApps)
            }
        }
    }

    // MARK: - Right: Models, Telemetry & Parameters

    private var controlsSection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error = vm.errorMessage ?? vm.modelManager.downloadError {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                // AI Engine Picker
                GroupBox("AI 引擎") {
                    VStack(spacing: 8) {
                        ForEach(SeparatorModel.allCases) { model in
                            modelCard(model)
                        }
                    }
                    .padding(.top, 4)
                }

                // Live Telemetry
                GroupBox("实时音频监测") {
                    VStack(spacing: 8) {
                        meterRow(label: "原声输入", value: vm.inputLevel, color: .blue)
                        meterRow(label: "人声输出", value: vm.outputLevel, color: .green)
                        HStack {
                            Text(vm.selectedModel == .deepFilter3 ? LocalizedStringKey("估计信噪比") : LocalizedStringKey("单块推理耗时"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if vm.isActive {
                                if vm.selectedModel == .deepFilter3 {
                                    Text(String(format: "%.1f dB · %.1f ms", vm.estimatedSNR, vm.inferenceMs))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(String(format: "%.1f ms / chunk", vm.inferenceMs))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Text("--")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.top, 4)
                }

                // Presets
                HStack(spacing: 8) {
                    Text("预设")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    ForEach(TurnDownPreset.allCases) { preset in
                        let isSelected = vm.selectedPreset == preset
                        Button(preset.localizedTitle) {
                            withAnimation(.spring(duration: 0.35, bounce: 0.14)) {
                                vm.applyPreset(preset)
                            }
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(isSelected ? .accentColor : .secondary.opacity(0.28))
                        .foregroundStyle(isSelected ? .white : .primary)
                    }
                }
                .animation(.snappy(duration: 0.22), value: vm.selectedPreset)

                // Sliders & Switches
                GroupBox("实时参数调节") {
                    VStack(spacing: 12) {
                        HStack(spacing: 16) {
                            Toggle("人声稳幅", isOn: $vm.vocalLeveler)
                                .font(.caption)
                            if vm.selectedModel == .deepFilter3 {
                                Toggle("中置人声优化", isOn: $vm.midOnly)
                                    .font(.caption)
                                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                            }
                            Spacer()
                        }

                        Divider()

                        sliderRow(
                            title: "最大衰减深度",
                            valueText: String(format: "%.0f dB", vm.attenLimitDB),
                            value: $vm.attenLimitDB,
                            range: 0.0...100.0
                        )
                        sliderRow(
                            title: "处理混合比",
                            valueText: "\(Int(vm.wetMix * 100))%",
                            value: $vm.wetMix,
                            range: 0.0...1.0
                        )
                        sliderRow(
                            title: "人声增益",
                            valueText: String(format: "%+.1f dB", vm.vocalGainDB),
                            value: $vm.vocalGainDB,
                            range: -12.0...12.0
                        )
                        sliderRow(
                            title: "低切滤波",
                            valueText: String(format: "%.0f Hz", vm.highPassHz),
                            value: $vm.highPassHz,
                            range: 20.0...250.0
                        )
                        if vm.selectedModel == .deepFilter3 {
                            sliderRow(
                                title: "后置滤波",
                                valueText: String(format: "%.3f", vm.postFilterBeta),
                                value: $vm.postFilterBeta,
                                range: 0.0...0.05
                            )
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .padding(.top, 4)
                    .animation(.snappy(duration: 0.25), value: vm.selectedModel)
                }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func modelCard(_ model: SeparatorModel) -> some View {
        let installed = vm.modelManager.isInstalled(model)
        let downloading = vm.modelManager.isDownloading(model)
        let selected = vm.selectedModel == model

        HStack(spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .font(.title3)
                .contentTransition(.symbolEffect(.replace))

            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .font(.callout.weight(.medium))
                Text(model.summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if downloading, let prog = vm.modelManager.downloadProgress[model] {
                    HStack(spacing: 6) {
                        ProgressView(value: prog)
                            .controlSize(.small)
                        Text("\(Int(prog * 100))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                }
            }

            Spacer()

            if downloading {
                Button("取消") {
                    vm.modelManager.cancelDownload(model)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            } else if !installed {
                Button("下载") {
                    vm.modelManager.startDownload(model)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            } else if !selected {
                Button("切换") {
                    withAnimation(.spring(duration: 0.3, bounce: 0.14)) {
                        vm.selectModel(model)
                    }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            } else {
                Text("当前")
                    .font(.caption2.bold())
                    .foregroundStyle(.green)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
        }
        .padding(8)
        .background(selected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(selected ? Color.accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .animation(.snappy(duration: 0.24), value: selected)
        .onTapGesture {
            if installed && !selected {
                withAnimation(.spring(duration: 0.3, bounce: 0.14)) {
                    vm.selectModel(model)
                }
            }
        }
    }

    private func meterRow(label: LocalizedStringKey, value: Float, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.15))
                    Capsule()
                        .fill(color)
                        .frame(width: max(0, geo.size.width * CGFloat(min(1, max(0, value)))))
                        .animation(.linear(duration: 0.06), value: value)
                }
            }
            .frame(height: 8)
        }
    }

    private func sliderRow(
        title: LocalizedStringKey,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: value.wrappedValue))
                    .animation(.spring(duration: 0.3, bounce: 0.1), value: value.wrappedValue)
            }
            Slider(value: value, in: range)
                .controlSize(.small)
                .animation(.spring(duration: 0.32, bounce: 0.12), value: value.wrappedValue)
        }
    }
}
