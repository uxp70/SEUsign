//
//  ServerView.swift
//  Feather
//
//  Created by samara on 6.05.2025.
//

import SwiftUI
import NimbleViews

// MARK: - View
struct ServerView: View {
	@Environment(\.scenePhase) private var _scenePhase
	@AppStorage("SEUsign.ipFix") private var _ipFix: Bool = true
	@AppStorage("SEUsign.serverMethod") private var _serverMethod: Int = 1
	@State private var _isCertificateTrusted: Bool?
	@State private var _isGuidePresenting = false
	private let _serverMethods: [String] = [.localized("Fully Local"), .localized("Semi Local")]

	/// iOS 18 and later refuse a fully local install from a sideloaded app.
	private var _fullyLocalUnavailable: Bool {
		if #available(iOS 18.0, *) { return true }
		return false
	}
	
	// MARK: Body
	var body: some View {
		Group {
			Section {
				Picker(.localized("Server Type"), systemImage: "server.rack", selection: $_serverMethod) {
					ForEach(_serverMethods.indices, id: \.description) { index in
						Text(_serverMethods[index]).tag(index)
					}
				}
				Toggle(.localized("Only use localhost address"), systemImage: "lifepreserver", isOn: $_ipFix)
					.disabled(_serverMethod != 1)
			}
			
			if _serverMethod == 0 {
				Section {
					if _fullyLocalUnavailable {
						Label {
							Text(.localized("Fully Local cannot start an install on iOS 18 or later. Switch to Semi Local: it needs no certificate."))
						} icon: {
							Image(systemName: "exclamationmark.triangle.fill")
								.foregroundStyle(.orange)
						}
					}
					
					LabeledContent {
						if let trusted = _isCertificateTrusted {
							Text(trusted ? .localized("Trusted") : .localized("Not Trusted"))
								.foregroundStyle(trusted ? .green : .secondary)
						} else {
							ProgressView()
						}
					} label: {
						Label(.localized("Local Certificate"), systemImage: "checkmark.shield")
					}
					
					Button {
						do {
							try LocalCertificateAuthority.openProfile()
						} catch {
							UIAlertController.showAlertWithOk(
								title: .localized("Local Certificate"),
								message: error.localizedDescription
							)
						}
					} label: {
						Label(.localized("Install Certificate Profile"), systemImage: "arrow.down.doc")
					}
					.disabled(_fullyLocalUnavailable)
					
					Button {
						_isGuidePresenting = true
					} label: {
						Label(.localized("Certificate Setup Guide"), systemImage: "questionmark.circle")
					}
					.fullScreenCover(isPresented: $_isGuidePresenting) {
						LocalCertificateNoticeView()
					}
				} footer: {
					Text(.localized("Semi Local is recommended: it needs no certificate and works on every iOS version. Fully Local serves the manifest from this device, so it needs SEUsign’s own certificate trusted here, and on iOS 18 and later a sideloaded app also needs entitlements this build does not have — use Semi Local there."))
				}
			}
		}
		.task(id: _serverMethod) {
			await _checkTrust()
		}
		.onChange(of: _scenePhase) { phase in
			guard phase == .active else { return }
			Task { await _checkTrust() }
		}
	}
	
	private func _checkTrust() async {
		guard _serverMethod == 0 else { return }
		_isCertificateTrusted = await Task.detached(priority: .userInitiated) {
			LocalCertificateAuthority.isTrusted()
		}.value
	}
}
