import SwiftUI

@main
struct MyApp: App {
    @State private var vm = TurnDownViewModel()

    var body: some Scene {
        WindowGroup("TurnDown") {
            ContentView(vm: vm)
        }
        .defaultSize(width: 640, height: 540)

        MenuBarExtra {
            if let app = vm.selectedApp {
                Text("当前目标：\(app.name)")
            } else {
                Text("未选择目标应用")
            }

            Button(vm.isActive ? LocalizedStringKey("停止处理") : LocalizedStringKey("开始处理")) {
                vm.toggleProcessing()
            }
            .disabled((vm.selectedApp == nil && !vm.isActive) || vm.isLoadingModel)

            Divider()

            Menu("切换引擎") {
                ForEach(SeparatorModel.allCases) { model in
                    let installed = vm.modelManager.isInstalled(model)
                    Toggle(
                        installed ? model.title : String(localized: "\(model.title) - 未下载"),
                        isOn: Binding(
                            get: { vm.selectedModel == model },
                            set: { _ in vm.selectModel(model) }
                        )
                    )
                    .disabled(!installed)
                }
            }

            Menu("快捷预设") {
                ForEach(TurnDownPreset.allCases) { preset in
                    Toggle(
                        preset.localizedTitle,
                        isOn: Binding(
                            get: { vm.selectedPreset == preset },
                            set: { _ in vm.applyPreset(preset) }
                        )
                    )
                }
            }

            Divider()

            Button("退出 TurnDown") {
                vm.stopProcessing()
                NSApplication.shared.terminate(nil)
            }
        } label: {
            Image(nsImage: vm.menuIcon.currentImage)
                .accessibilityLabel("TurnDown")
        }
    }
}
