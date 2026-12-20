//
//  ResolutionRecovery.swift
//  Swiss Knife
//
//  Аварийное восстановление разрешения экрана:
//    • маркер pending-apply и полный бэкап исходного plist;
//    • подтверждение после respring с автоматическим откатом по таймеру;
//    • запуск восстановления через swissknife://recover-resolution (Siri,
//      Быстрые команды) и аргумент запуска -recover-resolution;
//    • экран восстановления, не зависящий от основного интерфейса.
//

import Combine
import Foundation
import SwiftUI
import UIKit

final class ResolutionRecoveryController: ObservableObject {
    static let shared = ResolutionRecoveryController()

    enum State: Equatable {
        case idle
        case confirming(target: String, native: String, secondsRemaining: Int)
        case recovering(message: String)
        case recovered(message: String)
        case failed(message: String)
    }

    @Published private(set) var state: State = .idle

    let confirmationTimeout = 20

    private let launchDate = Date()
    private var launchHandled = false
    private var ticker: Timer?
    private var pendingConfirmation: ResolutionPendingApply?

    private init() {}

    // MARK: - App lifecycle

    func handleAppLaunch() {
        guard !launchHandled else { return }
        launchHandled = true

        let arguments = ProcessInfo.processInfo.arguments.map { $0.lowercased() }
        if arguments.contains(where: { $0.contains("recover-resolution") || $0.contains("reset-resolution") }) {
            recoverNow(reason: "аргумент запуска")
            return
        }

        guard state == .idle,
              let pending = ResolutionManager.shared.pendingApply(),
              pending.appliedAt < launchDate else {
            return
        }

        // Маркер пишется до изменения plist. Любой такой маркер с прошлого
        // запуска означает, что применение не было подтверждено пользователем:
        // показываем таймер и автоматически откатываемся, если экран чёрный
        // или подтверждение не получено.
        beginConfirmation(for: pending)
    }

    /// Вызывается при возврате приложения на передний план (включая случай,
    /// когда процесс пережил respring): показывает подтверждение, если
    /// применение разрешения всё ещё не подтверждено.
    func handleForeground() {
        guard launchHandled,
              state == .idle,
              let pending = ResolutionManager.shared.pendingApply(),
              pending.appliedAt < launchDate || pending.respringRequested else {
            return
        }
        beginConfirmation(for: pending)
    }

    // MARK: - URL handling

    /// Возвращает true, если URL относится к восстановлению разрешения.
    func handleOpenURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "swissknife" else { return false }
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        let query = (url.query ?? "").lowercased()
        let combined = host + path + query

        if combined.contains("confirm") {
            confirmKeep()
            return true
        }
        if combined.contains("recover") || combined.contains("reset") || combined.contains("restore") {
            recoverNow(reason: "URL \(url.absoluteString)")
            return true
        }
        ExploitLog.warning("Восстановление", "Неизвестная команда URL: \(url.absoluteString)")
        return false
    }

    // MARK: - Confirmation

    private func beginConfirmation(for pending: ResolutionPendingApply) {
        pendingConfirmation = pending
        state = .confirming(
            target: pending.targetLabel,
            native: "\(pending.nativeWidth) × \(pending.nativeHeight)",
            secondsRemaining: confirmationTimeout
        )
        ExploitLog.warning(
            "Восстановление",
            "Обнаружено неподтверждённое разрешение \(pending.targetLabel). Запуск подтверждения с автооткатом через \(confirmationTimeout) с."
        )
        startTicker()
    }

    private func startTicker() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        guard case .confirming(let target, let native, let seconds) = state else {
            stopTicker()
            return
        }
        let remaining = seconds - 1
        if remaining <= 0 {
            stopTicker()
            ExploitLog.warning("Восстановление", "Подтверждение не получено за \(confirmationTimeout) с — автоматический откат.")
            recoverNow(reason: "таймаут подтверждения")
        } else {
            state = .confirming(target: target, native: native, secondsRemaining: remaining)
        }
    }

    func confirmKeep() {
        if case .recovering = state { return }
        if case .recovered = state { return }
        stopTicker()
        if pendingConfirmation != nil || ResolutionManager.shared.pendingApply() != nil {
            ResolutionManager.shared.confirmPendingApply()
        }
        pendingConfirmation = nil
        state = .idle
    }

    // MARK: - Recovery

    func recoverNow(reason: String) {
        if case .recovering = state { return }
        if case .recovered = state { return }
        stopTicker()
        state = .recovering(message: L("Восстановление исходного разрешения…"))
        ExploitLog.warning("Восстановление", "Запуск восстановления: \(reason)")

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let outcome = try ResolutionManager.shared.recoverPendingResolution()
                DispatchQueue.main.async {
                    self.finishRecovery(
                        message: outcome.localizedDescription,
                        needsRespring: outcome != .nothingToRecover
                    )
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    self.finishRecovery(message: message, needsRespring: false, failed: true)
                }
            }
        }
    }

    private func finishRecovery(message: String, needsRespring: Bool, failed: Bool = false) {
        if failed {
            state = .failed(message: message)
            ExploitLog.error("Восстановление", "Восстановление не выполнено: \(message)")
            return
        }
        pendingConfirmation = nil
        state = .recovered(message: message)
        ExploitLog.success("Восстановление", "Восстановление выполнено: \(message)")
        if needsRespring {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                guard let self, case .recovered = self.state else { return }
                self.respringAfterRecovery()
            }
            // Если respring не завершил приложение, через несколько секунд
            // убираем статусный экран, чтобы он не перекрывал интерфейс.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                guard let self, case .recovered = self.state else { return }
                self.state = .idle
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, case .recovered = self.state else { return }
                self.state = .idle
            }
        }
    }

    func retryRecovery() {
        recoverNow(reason: "повтор после ошибки")
    }

    func dismissFailure() {
        state = .idle
    }

    private func respringAfterRecovery() {
        ExploitLog.info("Восстановление", "Перезапуск SpringBoard для применения восстановленного разрешения.")
        SwissKnifeManager.shared.respring()
    }
}

// MARK: - Recovery overlay

struct ResolutionRecoveryOverlay: View {
    @ObservedObject var controller: ResolutionRecoveryController

    var body: some View {
        switch controller.state {
        case .idle:
            EmptyView()
        case .confirming(let target, let native, let seconds):
            ZStack {
                Color.black.opacity(0.78)
                    .ignoresSafeArea()
                VStack(spacing: 18) {
                    Image(systemName: "display")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundColor(.orange)
                    Text(L("Подтвердите разрешение экрана"))
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    Text(L("Применено разрешение %@. Если изображение корректное — оставьте его. Если экран чёрный или не подтвердить изменение за %@ с, Swiss Knife автоматически вернёт исходное разрешение %@ и перезапустит SpringBoard.", target, String(seconds), native))
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                    Text(L("Автоматический откат через %@ с", String(seconds)))
                        .font(.system(.title3, design: .rounded).monospacedDigit())
                        .foregroundColor(.orange)
                    Button {
                        controller.confirmKeep()
                    } label: {
                        Text(L("Экран работает — оставить"))
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)

                    Button(role: .destructive) {
                        controller.recoverNow(reason: "кнопка подтверждения")
                    } label: {
                        Text(L("Вернуть исходное разрешение сейчас"))
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                .padding(24)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemBackground))
                )
                .padding(.horizontal, 24)
            }
        case .recovering(let message):
            recoveryStatusView(
                icon: "arrow.counterclockwise.circle.fill",
                tint: .orange,
                title: L("Восстановление разрешения"),
                message: message,
                showsProgress: true,
                buttons: []
            )
        case .recovered(let message):
            recoveryStatusView(
                icon: "checkmark.circle.fill",
                tint: .green,
                title: L("Исходное разрешение восстановлено"),
                message: L("%@ При необходимости SpringBoard будет перезапущен для применения изменений.", message),
                showsProgress: true,
                buttons: []
            )
        case .failed(let message):
            recoveryStatusView(
                icon: "exclamationmark.triangle.fill",
                tint: .red,
                title: L("Не удалось восстановить разрешение"),
                message: message,
                showsProgress: false,
                buttons: [
                    .init(title: L("Повторить"), tint: .orange, action: { controller.retryRecovery() }),
                    .init(title: L("Закрыть"), tint: .gray, action: { controller.dismissFailure() })
                ]
            )
        }
    }

    private struct OverlayButton {
        let title: String
        let tint: Color
        let action: () -> Void
    }

    private func recoveryStatusView(
        icon: String,
        tint: Color,
        title: String,
        message: String,
        showsProgress: Bool,
        buttons: [OverlayButton]
    ) -> some View {
        ZStack {
            Color.black.opacity(0.85)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundColor(tint)
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(message)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
                if showsProgress {
                    ProgressView()
                        .tint(.white)
                }
                ForEach(Array(buttons.enumerated()), id: \.offset) { _, button in
                    Button(action: button.action) {
                        Text(button.title)
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(button.tint)
                }
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemBackground))
            )
            .padding(.horizontal, 24)
        }
    }
}
