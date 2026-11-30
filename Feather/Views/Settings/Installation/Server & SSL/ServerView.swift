//
//  ServerView.swift
//  Feather
//
//  Created by samara on 6.05.2025.
//

import SwiftUI
import NimbleJSON
import NimbleViews

// MARK: - Extension: Model
extension ServerView {
	struct ServerPackModel: Decodable {
		var cert: String
		var ca: String
		var key: String
		var info: ServerPackInfo
		
		private enum CodingKeys: String, CodingKey {
			case cert, ca, key1, key2, info
		}
		
		init(from decoder: Decoder) throws {
			let container = try decoder.container(keyedBy: CodingKeys.self)
			cert = try container.decode(String.self, forKey: .cert)
			ca = try container.decode(String.self, forKey: .ca)
			let key1 = try container.decode(String.self, forKey: .key1)
			let key2 = try container.decode(String.self, forKey: .key2)
			key = key1 + key2
			info = try container.decode(ServerPackInfo.self, forKey: .info)
		}
		
		struct ServerPackInfo: Decodable {
			var issuer: Domains
			var domains: Domains
		}
		
		struct Domains: Decodable {
			var commonName: String
			
			private enum CodingKeys: String, CodingKey {
				case commonName = "commonName"
			}
		}
	}
}

// MARK: - View
struct ServerView: View {
	@Environment(\.scenePhase) private var _scenePhase
	@AppStorage("SEUsign.ipFix") private var _ipFix: Bool = false
	@AppStorage("SEUsign.serverMethod") private var _serverMethod: Int = 0
	@State private var _isCertificateTrusted: Bool?
	@State private var _isGuidePresenting = false
	private let _serverMethods: [String] = [.localized("Fully Local"), .localized("Semi Local")]
	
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
					
					Button {
						_isGuidePresenting = true
					} label: {
						Label(.localized("Certificate Setup Guide"), systemImage: "questionmark.circle")
					}
					.fullScreenCover(isPresented: $_isGuidePresenting) {
						LocalCertificateNoticeView()
					}
				} footer: {
					Text(.localized("Fully Local installs need SEUsign’s own certificate, which only works for this device’s local server. Install the profile, then turn on full trust for “SEUsign Local CA” in Settings › General › About › Certificate Trust Settings. Until then, iOS will not start an install."))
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
