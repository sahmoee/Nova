// QAUnlockGate.swift
// ─────────────────────────────────────────────────────────────────────────────
// Shared QACore — passcode gate that guards QAHubView.
//
// Uses system colors throughout — no app-specific color tokens.
// The QAAccessGate handles passcode logic and 10-minute rolling window.
// ─────────────────────────────────────────────────────────────────────────────

import SwiftUI

// MARK: - QAUnlockGate

/// Present this as a fullScreenCover. On successful unlock it transitions
/// directly to QAHubView without dismissing (avoids a flash).
struct QAUnlockGate: View {

    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var shake = false
    @State private var unlocked = false
    @State private var wrongCode = false

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()

            if unlocked {
                QAHubView(dismiss: { dismiss() })
                    .transition(.asymmetric(
                        insertion: .move(edge: .trailing),
                        removal: .opacity
                    ))
            } else {
                lockScreen
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: unlocked)
        .onAppear {
            if QAAccessGate.shared.isUnlocked { unlocked = true }
        }
    }

    // MARK: Lock screen

    private var lockScreen: some View {
        VStack(spacing: 0) {
            Spacer()

            // Header
            VStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(.secondary)
                Text("QA Access")
                    .font(.system(size: 22, weight: .semibold))
                Text(QA.config.appName + " · " + QA.config.version + " (\(QA.config.buildNumber))")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            Spacer().frame(height: 48)

            SecureField("QA password", text: $code)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .submitLabel(.go)
                .onSubmit(attempt)
                .frame(maxWidth: 320)
                .offset(x: shake ? -8 : 0)

            if wrongCode {
                Text("Incorrect password")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.top, 8)
            }

            Button("Unlock QA", action: attempt)
                .buttonStyle(.borderedProminent)
                .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .padding(.top, 20)

            Spacer()

            // Cancel
            Button("Cancel") { dismiss() }
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .padding(.bottom, 32)
        }
        .padding(.horizontal, 32)
    }

    // MARK: Attempt

    private func attempt() {
        if QAAccessGate.shared.unlock(with: code) {
            unlocked = true
        } else {
            code = ""
            wrongCode = true
            shake = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { shake = false }
        }
    }
}
