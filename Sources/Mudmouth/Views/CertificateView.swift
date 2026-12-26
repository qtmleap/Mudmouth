//
//  CertificateView.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/12.
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import SwiftUI
import X509

/// NOTE: 秘密鍵に由来する値はここに渡さない
private struct CertificateDetail: View {
    @Environment(Mudmouth.self)
    private var manager
    let certificate: Certificate

    var body: some View {
        Section(content: {
            LabeledContent(NSLocalizedString("ORGANIZATION", bundle: .module, comment: ""), content: {
                Text(certificate.orgnization)
            })
            LabeledContent(NSLocalizedString("COMMON_NAME", bundle: .module, comment: ""), content: {
                Text(certificate.commonName)
            })
            LabeledContent(NSLocalizedString("NOT_VALID_BEFORE", bundle: .module, comment: ""), content: {
                Text(certificate.notValidBefore.formatted())
                    .monospacedDigit()
            })
            LabeledContent(NSLocalizedString("NOT_VALID_AFTER", bundle: .module, comment: ""), content: {
                Text(certificate.notValidAfter.formatted())
                    .monospacedDigit()
            })
        }, header: {
            Text("HEADER_GENERAL", bundle: .module)
        })
        Section(content: {
            LabeledContent(NSLocalizedString("ALGORITHM", bundle: .module, comment: ""), content: {
                Text(certificate.signature.description)
            })
            LabeledContent(NSLocalizedString("CERTIFICATE_SHA256_HASH", bundle: .module, comment: ""), content: {
                fingerprint(certificate.sha256Hash)
            })
            LabeledContent(NSLocalizedString("PUBLIC_KEY_SHA256_FINGERPRINT", bundle: .module, comment: ""), content: {
                fingerprint(certificate.publicKey.sha256Fingerprint)
            })
        }, header: {
            Text("HEADER_KEY_INFORMATION", bundle: .module)
        })
        Section(content: {
            LabeledContent(NSLocalizedString("CERTIFICATE_VERIFIED", bundle: .module, comment: ""), content: {
                CheckStatus(manager.isCAIdentityValid)
            })
            LabeledContent(NSLocalizedString("CERTIFICATE_INSTALLED", bundle: .module, comment: ""), content: {
                CheckStatus(manager.isVerified)
            })
            LabeledContent(NSLocalizedString("CERTIFICATE_TRUSTED", bundle: .module, comment: ""), content: {
                CheckStatus(manager.isTrusted)
            })
        }, header: {
            Text("HEADER_CERTIFICATE_VALIDATION", bundle: .module)
        }, footer: {
            Text("FOOTER_CERTIFICATE_VALIDATION", bundle: .module)
        })
    }

    private func fingerprint(_ value: String) -> some View {
        Text(value)
            .monospaced()
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }
}

public struct CertificateView: View {
    @Environment(Mudmouth.self) private var manager
    @State private var isPresented: Bool = false
    @State private var isRegenerating = false
    @State private var regenerationError: String?

    public init() {}

    public var body: some View {
        Form(content: {
            if let certificate = manager.certificate {
                CertificateDetail(certificate: certificate)
            } else if manager.caLoadError == nil {
                // Loaded when this view appears.
                ProgressView()
                    .frame(maxWidth: .infinity)
            } else {
                Section(content: {
                    Text((manager.caLoadError ?? .caUnavailable).localizedDescription)
                    Button(action: {
                        // Loads the certificate first, because there is none.
                        manager.refreshCertificateStatus()
                    }, label: {
                        Text("BUTTON_RELOAD_CERTIFICATE", bundle: .module)
                    })
                })
            }
            Section(content: {
                Button(action: {
                    isPresented.toggle()
                }, label: {
                    Text("GENERATE_NEW_CERTIFICATE", bundle: .module)
                })
                .disabled(isRegenerating)
                .confirmationDialog(NSLocalizedString("DIALOG_REGENERATE_CERTIFICATE_TITLE", bundle: .module, comment: ""), isPresented: $isPresented, titleVisibility: .visible, actions: {
                    Button(role: .cancel, action: {}, label: {
                        Text("ACTION_CANCEL", bundle: .module)
                    })
                    Button(role: .destructive, action: regenerate, label: {
                        Text("ACTION_REVOKE_CERTIFICATE", bundle: .module)
                    })
                })
            }, header: {
                Text("HEADER_CERTIFICATE_UTILS", bundle: .module)
            })
        })
        .navigationTitle(Text("TITLE_CERTIFICATE"))
        .navigationBarTitleDisplayMode(.inline)
        .alert(Text("TITLE_CERTIFICATE_REGENERATION_ERROR", bundle: .module), isPresented: isRegenerationErrorPresented, actions: {}, message: {
            Text(regenerationError ?? "")
        })
        .onAppear {
            manager.refreshCertificateStatus()
        }
    }

    private func regenerate() {
        guard !isRegenerating else { return }
        isRegenerating = true
        Task { @MainActor in
            defer { isRegenerating = false }
            do {
                try await manager.regenerateCAKeyPair()
            } catch {
                regenerationError = error.localizedDescription
            }
        }
    }

    private var isRegenerationErrorPresented: Binding<Bool> {
        .init(
            get: { regenerationError != nil },
            set: { isPresented in
                if !isPresented {
                    regenerationError = nil
                }
            },
        )
    }
}

#Preview {
    NavigationView(content: {
        CertificateView()
    })
    .environment(Mudmouth.default)
}
