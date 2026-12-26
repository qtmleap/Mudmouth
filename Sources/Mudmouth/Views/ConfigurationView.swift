//
//  ConfigurationView.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/11.
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import BetterSafariView
import SwiftUI

struct CheckStatus: View {
    let status: Bool

    init(_ status: Bool) {
        self.status = status
    }

    var body: some View {
        Image(systemName: status ? "checkmark" : "xmark")
            .foregroundStyle(status ? .green : .red)
            .fontWeight(.bold)
    }
}

public struct ConfigurationView: View {
    @Environment(Mudmouth.self) private var manager
    @Environment(\.dismiss) private var dismiss
    @State private var isPresented: Bool = false
    @State private var isEnabled: Bool = false
    @State private var contentId: ContentId = .SP2
    @State private var setupError: String?
    private var proxy: X509Proxy = .default
    private let startCapture: (@MainActor () async throws -> Void)?

    /// - Parameter startCapture: Starts the tunnel with the hosts the user configured.
    ///   When `nil`, the VPN toggle is disabled: there is no built-in host list to fall back to.
    public init(startCapture: (@MainActor () async throws -> Void)? = nil) {
        self.startCapture = startCapture
    }

    public var body: some View {
        Form(content: {
            Section(content: {
                Button(action: {
                    Task(priority: .background, operation: {
                        UIApplication.shared.open(URL(string: "https://apps.apple.com/app/id1234806557")!)
                    })
                }, label: {
                    LabeledContent(content: {
                        CheckStatus(manager.isAPPInstalled)
                    }, label: {
                        Label(NSLocalizedString("LABEL_INSTALL_NSO", bundle: .module, comment: ""), systemImage: "switch.2")
                    })
                })
                Button(action: {
                    UIApplication.shared.open(URL(string: "com.nintendo.znca://znca/game/4834290508791808")!)
                }, label: {
                    Label(NSLocalizedString("LABEL_OPEN_NSO", bundle: .module, comment: ""), systemImage: "link")
                })
            }, header: {
                Text("HEADER_NSO", bundle: .module)
            }, footer: {
                Text("FOOTER_NSO", bundle: .module)
            })
            Section(content: {
                Button(action: {
                    Task(priority: .background, operation: {
                        try await manager.installVPN()
                    })
                }, label: {
                    LabeledContent(content: {
                        CheckStatus(manager.isVPNInstalled)
                    }, label: {
                        Label(NSLocalizedString("LABEL_INSTALL_VPN", bundle: .module, comment: ""), systemImage: "lock.shield.fill")
                    })
                })
                Button(action: {
                    Task(priority: .background, operation: {
                        try await manager.requestAuthorization(options: [.alert])
                    })
                }, label: {
                    LabeledContent(content: {
                        CheckStatus(manager.isAuthorized)
                    }, label: {
                        Label(NSLocalizedString("LABEL_NOTIFICATION_VERIFIED", bundle: .module, comment: ""), systemImage: "bell.fill")
                    })
                })
                LabeledContent(content: {
                    CheckStatus(manager.isConnected)
                }, label: {
                    Label(NSLocalizedString("LABEL_CONNECTION_STATUS_VPN", bundle: .module, comment: ""), systemImage: "network")
                })
                Toggle(isOn: $isEnabled, label: {
                    Text(NSLocalizedString("LABEL_TOGGLE_VPN", bundle: .module, comment: ""))
                })
                .disabled(startCapture == nil)
            }, header: {
                Text("HEADER_VPN", bundle: .module)
            }, footer: {
                Text("FOOTER_VPN", bundle: .module)
            })
            Section(content: {
                NavigationLink(destination: {
                    CertificateView()
                }, label: {
                    Label(NSLocalizedString("LABEL_CERTIFICATE_INFO", bundle: .module, comment: ""), systemImage: "key.fill")
                })
                Button(action: downloadCertificate, label: {
                    Label(NSLocalizedString("LABEL_DOWNLOAD_CERT", bundle: .module, comment: ""), systemImage: "square.and.arrow.down.fill")
                })
                Button(action: {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }, label: {
                    LabeledContent(content: {
                        CheckStatus(manager.isVerified)
                    }, label: {
                        Label(NSLocalizedString("LABEL_VERIFY_CERT", bundle: .module, comment: ""), systemImage: "checkmark.seal.fill")
                    })
                })
                Button(action: {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }, label: {
                    LabeledContent(content: {
                        CheckStatus(manager.isTrusted)
                    }, label: {
                        Label(NSLocalizedString("LABEL_TRUST_CERT", bundle: .module, comment: ""), systemImage: "checkmark.shield.fill")
                    })
                })
            }, header: {
                Text("HEADER_CERT", bundle: .module)
            }, footer: {
                Text("FOOTER_CERT", bundle: .module)
            })
            Section(content: {
                Picker(selection: $contentId, content: {
                    ForEach(ContentId.allCases, content: { contentId in
                        Text(contentId.description)
                            .tag(contentId)
                    })
                }, label: {
                    Text("LABEL_GAME_CONTENT_ID", bundle: .module)
                })
                Button(action: {
                    manager.openURL(contentId)
                }, label: {
                    Label(NSLocalizedString("LABEL_OPEN", bundle: .module, comment: ""), systemImage: "link")
                })
                Button(action: {
                    dismiss()
                }, label: {
                    Text("LABEL_DONE", bundle: .module)
                })
            })
        })
        .onChange(of: isEnabled, perform: { value in
            guard value else {
                manager.stopVPNTunnel()
                return
            }
            Task { @MainActor in
                do {
                    try await startCapture?()
                } catch {
                    setupError = error.localizedDescription
                    isEnabled = false
                }
            }
        })
        .alert(Text("TITLE_SETUP_ERROR", bundle: .module), isPresented: Binding(get: { setupError != nil }, set: {
            if !$0 {
                setupError = nil
            }
        })) {
            Button(role: .cancel, action: { setupError = nil }, label: { Text("BUTTON_OK", bundle: .module) })
        } message: { Text(verbatim: setupError ?? "") }
        .sheet(isPresented: $isPresented, content: {
            SafariView(url: proxy.url)
                .onAppear(perform: {
                    try? proxy.start()
                })
                .onDisappear(perform: {
                    try? proxy.stop()
                })
        })
        .navigationTitle(Text("TITLE_CONFIGURATION", bundle: .module))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            manager.refreshCertificateStatusIfAuthorized()
        }
    }

    private func downloadCertificate() {
        Task { @MainActor in
            do {
                try CaptureAuthorization.requireConsent()
                // The server reads the certificate from the Keychain, where the first load is what creates it.
                _ = try await manager.reloadCAIdentityIfNeeded().get()
                isPresented = true
            } catch {
                setupError = error.localizedDescription
            }
        }
    }
}

#Preview {
    ConfigurationView()
}
