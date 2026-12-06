import AppKit
import SwiftUI

struct ProwlRemoteSettingsView: TranslatingView {
    @EnvironmentObject var appViewModel: AppViewModel
    @ObservedObject var service: ProwlRemoteService
    @State private var portText = ""

    private var validPort: UInt16? {
        guard !portText.isEmpty, portText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = UInt16(portText), value > 0 else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MenuBarLayoutTokens.space4) {
            Toggle(isOn: Binding(get: { service.enabled }, set: { service.setEnabled($0) })) {
                Label(tr("prowl.title"), systemImage: "network")
            }
            .toggleStyle(.switch)
            .accessibilityIdentifier("prowl.enabled")
            Text(statusText)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("prowl.status")
            if service.enabled {
                HStack {
                    Text(tr("prowl.port"))
                    Spacer()
                    TextField(tr("prowl.port"), text: $portText)
                        .frame(width: 62)
                        .multilineTextAlignment(.trailing)
                        .onSubmit { applyPort() }
                    Button(tr("prowl.apply")) { applyPort() }
                        .disabled(validPort == nil || validPort == service.port)
                }
                if validPort == nil {
                    Text(tr("prowl.invalid_port")).foregroundStyle(.secondary)
                }
                if let ip = service.address {
                    let endpoint = "\(ip):\(service.port)"
                    HStack {
                        Text(verbatim: endpoint).textSelection(.enabled)
                        Button {
                            appViewModel.copyTextToPasteboard(endpoint)
                        } label: {
                            Label(tr("prowl.copy"), systemImage: "doc.on.doc")
                        }
                    }
                }
                if case let .needsLogin(url?) = service.state {
                    Button(tr("prowl.login")) { NSWorkspace.shared.open(url) }
                        .accessibilityIdentifier("prowl.login")
                }
                if service.showDNSHint {
                    Text(tr("prowl.dns_hint")).foregroundStyle(.secondary)
                }
            }
        }
        .controlSize(.small)
        .font(.app(size: MenuBarLayoutTokens.FontSize.body, weight: .regular))
        .menuRowPadding(vertical: MenuBarLayoutTokens.space4)
        .onAppear { portText = String(service.port) }
    }

    private var statusText: String {
        switch service.state {
        case .disabled: tr("prowl.disabled")
        case .starting: tr("prowl.starting")
        case .needsLogin: tr("prowl.needs_login")
        case .needsApproval: tr("prowl.needs_approval")
        case .waitingForProwl: tr("prowl.waiting")
        case .portInUse: tr("prowl.in_use")
        case .ready: tr("prowl.ready")
        case let .error(key): tr(key)
        }
    }

    private func applyPort() {
        guard let validPort else { return }
        service.setPort(validPort)
        portText = String(validPort)
    }
}
