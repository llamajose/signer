import SwiftUI

struct TwoFactorSheet: View {
    let prompt: TwoFactorPrompt
    let onAction: (TwoFactorAction) -> Void

    @State private var code = ""
    @State private var submitted = false
    @FocusState private var codeFocused: Bool

    private var canEnterCode: Bool { prompt.method != .unknown }

    private var otherNumbers: [TrustedPhone] {
        prompt.numbers.filter { $0.id != prompt.selectedNumberId }
    }

    private var selectedNumber: String? {
        prompt.numbers.first { $0.id == prompt.selectedNumberId }?.number
    }

    private var explanation: String {
        switch prompt.method {
        case .trustedDevice:
            "Enter the code shown on your other Apple devices."
        case .sms:
            "Enter the code texted to \(selectedNumber ?? "your phone")."
        case .unknown:
            "That method didn't work. Choose where to send a new code."
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if canEnterCode {
                        TextField("000000", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .font(.system(.title, design: .monospaced))
                            .multilineTextAlignment(.center)
                            .focused($codeFocused)
                            .onChange(of: code) { _, new in
                                let digits = String(new.filter(\.isNumber).prefix(6))
                                if digits != new { code = digits }
                                if digits.count == 6 { submit() }
                            }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(explanation)
                        if let error = prompt.lastError {
                            Text(error).foregroundStyle(.red)
                        }
                    }
                }

                Section("Other options") {
                    if prompt.method != .trustedDevice {
                        Button("Send to my Apple devices") { onAction(.sendToDevices) }
                    }
                    ForEach(otherNumbers, id: \.id) { phone in
                        Button("Text \(phone.number)") { onAction(.sendSms(numberId: phone.id)) }
                    }
                    if canEnterCode {
                        Button("Resend code") { onAction(.resend) }
                    }
                }
            }
            .navigationTitle("Verification Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onAction(.cancel) }
                }
                if canEnterCode {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Verify", action: submit).disabled(code.count != 6 || submitted)
                    }
                }
            }
            .onAppear { codeFocused = canEnterCode }
        }
        .presentationDetents([.medium, .large])
    }

    private func submit() {
        guard code.count == 6, !submitted else { return }
        submitted = true
        onAction(.submitCode(code: code))
    }
}

#Preview {
    TwoFactorSheet(
        prompt: TwoFactorPrompt(
            method: .sms,
            numbers: [TrustedPhone(id: 1, number: "(•••) •••-••12"), TrustedPhone(id: 2, number: "(•••) •••-••34")],
            selectedNumberId: 1,
            lastError: nil),
        onAction: { _ in })
}
