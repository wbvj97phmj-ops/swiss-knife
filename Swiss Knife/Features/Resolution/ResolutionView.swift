//
//  ResolutionView.swift
//  Swiss Knife
//
//  Screen resolution editor for the hotd0g engine.
//  The editor stays inactive until hotd0g is started from the main screen
//  with "Запустить эксплойт" (Run exploit).
//

import Combine
import SwiftUI
import UIKit

struct ResolutionView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var mgr: SwissKnifeManager

    @State private var heightText = String(ResolutionView.nativeSize.height)
    @State private var widthText = String(ResolutionView.nativeSize.width)
    @State private var savedSize: ResolutionSize?
    @State private var alertMessage: String?
    @State private var lockedRatio: Double?
    @State private var isConnected = ResolutionManager.isReady
    @State private var isBusy = false
    @State private var isApplying = false
    @State private var progressSuccess = false
    @State private var showingPresets = false
    @State private var pendingRiskAction: ResolutionRiskAction?
    @State private var showingRiskWarning = false
    @State private var countdownAction: ResolutionRiskAction?
    @State private var countdownRemaining = 0
    @State private var countdownDeadline: Date?
    @State private var showCopiedRecoveryAlert = false

    private let countdownTicker = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    // MARK: - Device geometry

    private static var nativeSize: ResolutionSize {
        let bounds = UIScreen.main.nativeBounds
        return ResolutionSize(width: Int(bounds.width), height: Int(bounds.height))
    }

    private var native: ResolutionSize { Self.nativeSize }

    private var nativeDisplay: Display {
        Display(width: native.width, height: native.height)
    }

    private var model: String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let matches = Display.catalog.filter { $0.models.contains { $0.ids.contains(machine) } }
        let row = matches.first { $0.id == nativeDisplay.id } ?? matches.first
        return row?.models.first { $0.ids.contains(machine) }?.name.components(separatedBy: " (").first ?? UIDevice.current.model
    }

    // MARK: - Input state

    private var targetSize: ResolutionSize? {
        guard let height = Int(heightText), let width = Int(widthText) else { return nil }
        let size = ResolutionSize(width: width, height: height)
        return size.isValid ? size : nil
    }

    private var targetDisplay: Display? {
        guard let size = targetSize else { return nil }
        return Display(width: size.width, height: size.height)
    }

    private var presetLabel: String {
        guard let size = targetSize else { return L("Другое") }
        if size == native { return L("Нативный") }
        let identifier = size.label
        return Display.catalog.contains { $0.id == identifier } ? identifier : L("Другое")
    }

    private var hasUnsavedChanges: Bool {
        guard let target = targetSize else { return true }
        return target != (savedSize ?? native)
    }

    /// Проверка безопасности: несовместимое соотношение сторон или слишком
    /// большая площадь кадра — главные причины чёрного экрана после respring.
    private var targetSafetyError: ResolutionManagerError? {
        guard let size = targetSize else { return nil }
        return ResolutionManager.safetyError(
            width: size.width,
            height: size.height,
            nativeWidth: native.width,
            nativeHeight: native.height
        )
    }

    private var isCountingDown: Bool {
        countdownAction != nil
    }

    // MARK: - Body

    var body: some View {
        Form {
            headerSection
            pixelsSection
            progressSection
            actionsSection
            recoverySection
        }
        .navigationTitle(L("Разрешение экрана"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingPresets) {
            DisplayPicker(native: nativeDisplay, selectedID: targetDisplay?.id) { row in
                guard let row else {
                    lockedRatio = nil
                    return
                }
                heightText = String(row.height)
                widthText = String(row.width)
                if lockedRatio != nil { lockedRatio = Double(row.width) / Double(row.height) }
            }
        }
        .onAppear {
            refresh()
        }
        .alert(L("Предупреждение"), isPresented: $showingRiskWarning) {
            Button(L("НЕТ"), role: .cancel) {
                pendingRiskAction = nil
            }
            Button(L("Да, я понял, что делать в случае проблем с телефоном"), role: .destructive) {
                let action = pendingRiskAction
                pendingRiskAction = nil
                if let action {
                    startCountdown(for: action)
                }
            }
        } message: {
            Text(L("Подумайте, стоит ли рисковать вашими данными. Вы делаете это на свой страх и риск. В случае чёрного экрана: если ваша iOS 27 или выше — зайдите в режим восстановления (Recovery) и сбросьте устройство до заводских настроек. Если версия ниже — сбрасывайте через компьютер, но вам придётся обновиться до последней iOS. При проблемах мы постараемся помочь, но, возможно, не сможем."))
        }
        .alert(L("Ссылка скопирована"), isPresented: $showCopiedRecoveryAlert) {
            Button(L("OK"), role: .cancel) {}
        } message: {
            Text(L("swissknife://recover-resolution"))
        }
        .onReceive(countdownTicker) { _ in
            guard let action = countdownAction, let deadline = countdownDeadline else { return }
            let remaining = Int(ceil(deadline.timeIntervalSinceNow))
            if remaining > 0 {
                if countdownRemaining != remaining {
                    countdownRemaining = remaining
                }
            } else {
                countdownAction = nil
                countdownDeadline = nil
                countdownRemaining = 0
                switch action {
                case .apply:
                    applyChanges()
                case .reset:
                    resetToNativeBase()
                }
            }
        }
        .compatibleOnChange(of: scenePhase) { _, newPhase in
            if newPhase != .active && isCountingDown {
                cancelCountdown()
            }
        }
        .onDisappear {
            cancelCountdown()
        }
        .resolutionScrollDismissesKeyboard()
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(L("Готово")) {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
            }
        }

    }

    // MARK: - Sections

    private var headerSection: some View {
        Section {
            HStack {
                Text(model)
                    .font(.headline)
                Spacer()
                Text("\(native.width) × \(native.height)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        } header: {
            Text(L(ResolutionManager.isJailbreakMode ? "Кастомное разрешение" : "Дисплей"))
        } footer: {
            if !isConnected {
                Text(L("Нажмите «Запустить эксплойт» на главном экране, чтобы включить hotd0g."))
            }
        }
    }

    private var pixelsSection: some View {
        Section {
            Button { showingPresets = true } label: {
                HStack {
                    Text(L("Пресет")).foregroundColor(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.bold())
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .disabled(!isConnected || isBusy || isCountingDown)

            dimensionField(L("Высота"), text: input(height: true))
                .disabled(!isConnected || isBusy || isCountingDown)
            dimensionField(L("Ширина"), text: input(height: false))
                .disabled(!isConnected || isBusy || isCountingDown)

            Toggle(L("Зафиксировать соотношение сторон"), isOn: Binding(
                get: { lockedRatio != nil },
                set: { lockedRatio = $0 ? targetSize.map { Double($0.width) / Double($0.height) } : nil }
            ))
            .disabled(!isConnected || isBusy || isCountingDown || (targetSize == nil && lockedRatio == nil))
        } header: {
            Text(L("Пиксели"))
        } footer: {
            if let issue = targetSafetyError {
                Text(issue.localizedDescription)
                    .foregroundColor(.red)
            } else if targetDisplay == nil {
                Text(L("Ширина 320–4096 px · Высота 480–4096 px"))
            } else {
                Text(L("Допустимы только разрешения с соотношением сторон экрана и в безопасных пределах по количеству пикселей."))
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var progressSection: some View {
        if let action = countdownAction {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "timer")
                            .font(.body.weight(.semibold))
                            .foregroundColor(.orange)
                        Text(countdownStatus(for: action))
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                        Spacer(minLength: 0)
                    }

                    Button(role: .destructive) {
                        cancelCountdown()
                    } label: {
                        Text(action == .apply ? L("Отменить применение") : L("Отменить восстановление"))
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                .padding(.vertical, 4)
            } footer: {
                Text(action == .apply
                     ? L("Нажмите «Отменить применение» в любой момент до окончания таймера, чтобы разрешение не изменилось.")
                     : L("Нажмите «Отменить восстановление» в любой момент до окончания таймера, чтобы отменить действие."))
            }
        }
        if isApplying || progressSuccess || alertMessage != nil {
            Section {
                RunningProgressBar(
                    isSuccess: progressSuccess && !isApplying && alertMessage == nil,
                    isError: alertMessage != nil,
                    errorMessage: alertMessage,
                    customStatus: isApplying ? "Применить разрешение экрана" : nil,
                    isActive: isApplying,
                    onDismiss: {
                        alertMessage = nil
                        progressSuccess = false
                    }
                )
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            }
        }
    }

    private var actionsSection: some View {
        Section {
            Button {
                requestRiskAction(.apply)
            } label: {
                ActionRowLabel(
                    title: L("Применить разрешение экрана"),
                    systemImage: "paintpalette.fill",
                    tint: .blue,
                    titleColor: .primary,
                    isEmphasized: true
                )
            }
            .disabled(!isConnected || targetSize == nil || targetSafetyError != nil || isBusy || isCountingDown)

            Button {
                requestRiskAction(.reset)
            } label: {
                ActionRowLabel(
                    title: L("Восстановить оригинал системы"),
                    systemImage: "arrow.counterclockwise",
                    tint: .orange,
                    titleColor: .orange,
                    isEmphasized: false
                )
            }
            .disabled(!isConnected || isBusy || isCountingDown)
        } header: {
            Text(L("Действия"))
        } footer: {
            if ResolutionManager.isJailbreakMode {
                Text(L("Вы делаете это на свой страх и риск. Подумайте, стоит ли рисковать вашими данными. При проблемах мы постараемся помочь, но, возможно, не сможем."))
            } else {
                Text(L("Вы делаете это на свой страх и риск. Подумайте, стоит ли рисковать вашими данными: при чёрном экране может потребоваться сброс устройства."))
            }
        }
    }

    private var recoverySection: some View {
        Section {
            Button {
                UIPasteboard.general.string = "swissknife://recover-resolution"
                showCopiedRecoveryAlert = true
            } label: {
                Label(L("Скопировать ссылку восстановления"), systemImage: "doc.on.doc")
            }
            Button(role: .destructive) {
                ResolutionRecoveryController.shared.recoverNow(reason: "кнопка в настройках разрешения")
            } label: {
                Label(L("Аварийно вернуть исходное разрешение"), systemImage: "arrow.counterclockwise.circle")
            }
        } header: {
            Text(L("Восстановление при чёрном экране"))
        } footer: {
            Text(L("Если после применения экран стал чёрным, снова запустите Swiss Knife (например, через Siri: «Открыть Swiss Knife») — приложение автоматически вернёт исходное разрешение через 20 секунд даже без нажатий. Также можно открыть ссылку swissknife://recover-resolution через Быстрые команды (Siri) или передать аргумент запуска -recover-resolution."))
        }
    }

    // MARK: - Rows and fields

    private func infoRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
    }

    private func input(height: Bool) -> Binding<String> {
        Binding(get: { height ? heightText : widthText }, set: { text in
            let digits = String(text.filter { $0.isASCII && $0.isNumber }.prefix(4))
            if height { heightText = digits } else { widthText = digits }
            guard let ratio = lockedRatio, let value = Double(digits), value > 0 else { return }
            if height {
                widthText = String(Int((value * ratio).rounded()))
            } else {
                heightText = String(Int((value / ratio).rounded()))
            }
        })
    }

    private func dimensionField(_ title: String, text: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, text: text)
                .keyboardType(.numberPad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .multilineTextAlignment(.trailing)
                .frame(minWidth: 80, maxWidth: 160)
                .monospacedDigit()
                .accessibilityLabel(title)
                .accessibilityValue(text.wrappedValue)
        }
    }

    // MARK: - Actions

    private func requestRiskAction(_ action: ResolutionRiskAction) {
        guard ensureConnected(), !isBusy, !isCountingDown else { return }
        if action == .apply {
            guard let size = targetSize else { return }
            if let safety = ResolutionManager.safetyError(
                width: size.width,
                height: size.height,
                nativeWidth: native.width,
                nativeHeight: native.height
            ) {
                alertMessage = nil
                progressSuccess = false
                pendingRiskAction = nil
                showingRiskWarning = false
                DispatchQueue.main.async {
                    self.alertMessage = safety.localizedDescription
                }
                return
            }
        }
        pendingRiskAction = action
        showingRiskWarning = true
    }

    private func startCountdown(for action: ResolutionRiskAction) {
        guard ensureConnected(), !isBusy, !isCountingDown else { return }
        if action == .apply {
            guard let size = targetSize,
                  ResolutionManager.safetyError(
                      width: size.width,
                      height: size.height,
                      nativeWidth: native.width,
                      nativeHeight: native.height
                  ) == nil else { return }
        }
        alertMessage = nil
        progressSuccess = false
        countdownRemaining = 10
        countdownDeadline = Date().addingTimeInterval(10)
        countdownAction = action
    }

    private func cancelCountdown() {
        countdownAction = nil
        countdownDeadline = nil
        countdownRemaining = 0
    }

    private func countdownStatus(for action: ResolutionRiskAction) -> String {
        switch action {
        case .apply:
            return String(format: L("Применение разрешения через %ld с"), Int64(countdownRemaining))
        case .reset:
            return String(format: L("Восстановление оригинала через %ld с"), Int64(countdownRemaining))
        }
    }

    private func refresh() {
        DispatchQueue.global(qos: .userInitiated).async {
            let started = ResolutionManager.isReady
            var saved: ResolutionSize?
            if started {
                saved = try? ResolutionManager.shared.currentOverride()
            }
            DispatchQueue.main.async {
                isConnected = ResolutionManager.isReady
                savedSize = saved
                if let saved {
                    heightText = String(saved.height)
                    widthText = String(saved.width)
                } else {
                    heightText = String(native.height)
                    widthText = String(native.width)
                }
            }
        }
    }

    private func applyChanges() {
        guard ensureConnected(), let size = targetSize, !isBusy else { return }
        if let safety = ResolutionManager.safetyError(
            width: size.width,
            height: size.height,
            nativeWidth: native.width,
            nativeHeight: native.height
        ) {
            alertMessage = safety.localizedDescription
            return
        }

        isBusy = true
        isApplying = true
        progressSuccess = false
        alertMessage = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try ResolutionManager.shared.setResolution(width: size.width, height: size.height, nativeWidth: native.width, nativeHeight: native.height)
                DispatchQueue.main.async {
                    savedSize = size
                    isBusy = false
                    isApplying = false
                    isConnected = ResolutionManager.isReady
                    progressSuccess = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        ResolutionManager.shared.markRespringRequested()
                        mgr.respring()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    isBusy = false
                    isApplying = false
                    isConnected = ResolutionManager.isReady
                    progressSuccess = false
                    alertMessage = error.localizedDescription
                }
            }
        }
    }

    private func resetToNativeBase() {
        guard ensureConnected(), !isBusy else { return }

        isBusy = true
        isApplying = true
        progressSuccess = false
        alertMessage = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try ResolutionManager.shared.resetResolution()
                DispatchQueue.main.async {
                    isBusy = false
                    isApplying = false
                    isConnected = ResolutionManager.isReady
                    savedSize = nil
                    heightText = String(native.height)
                    widthText = String(native.width)
                    if lockedRatio != nil { lockedRatio = Double(native.width) / Double(native.height) }
                    progressSuccess = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        mgr.respring()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    isBusy = false
                    isApplying = false
                    isConnected = ResolutionManager.isReady
                    progressSuccess = false
                    alertMessage = error.localizedDescription
                }
            }
        }
    }

    private func ensureConnected() -> Bool {
        isConnected = ResolutionManager.isReady
        guard isConnected else {
            alertMessage = ResolutionManagerError.engineNotStarted.localizedDescription
            return false
        }
        return true
    }

}

private enum ResolutionRiskAction {
    case apply
    case reset
}

private extension View {
    @ViewBuilder
    func resolutionScrollDismissesKeyboard() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }

    @ViewBuilder
    func resolutionPresentationDetents() -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDetents([.medium, .large])
        } else {
            self
        }
    }
}
