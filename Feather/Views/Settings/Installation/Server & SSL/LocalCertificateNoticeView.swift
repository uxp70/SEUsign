//
//  LocalCertificateNoticeView.swift
//  Feather
//
//  Explains the one-time step that makes Fully Local installs work: SEUsign
//  signs its own local server certificate, and iOS only trusts it after the
//  profile is installed and full trust is turned on.
//

import SwiftUI
import NimbleExtensions
import NimbleViews

struct LocalCertificateNoticeView: View {
	@Environment(\.dismiss) private var _dismiss
	@Environment(\.scenePhase) private var _scenePhase
	@State private var _isTrusted: Bool?

	var body: some View {
		NBNavigationView(.localized("Local Certificate"), displayMode: .inline) {
			NBList(.localized("Local Certificate"), displayMode: .inline) {
				Section {
					LabeledContent {
						if let trusted = _isTrusted {
							Text(trusted ? .localized("Trusted") : .localized("Not Trusted"))
								.foregroundStyle(trusted ? .green : .secondary)
						} else {
							ProgressView()
						}
					} label: {
						Label(.localized("Local Certificate"), systemImage: "checkmark.shield")
					}
				} footer: {
					Text(.localized("Fully Local installs need SEUsign’s own certificate. It only works for this device’s local server, and iOS only trusts it after the profile is installed and turned on below."))
				}

				Section(header: Text(.localized("Steps"))) {
					_step(
						1,
						.localized("Install Certificate Profile"),
						.localized("Safari downloads a small profile. Tap Allow when iOS asks.")
					)
					_step(
						2,
						.localized("Settings › General › VPN & Device Management"),
						.localized("Tap the SEUsign Local Certificate profile, then Install.")
					)
					_step(
						3,
						.localized("Settings › General › About › Certificate Trust Settings"),
						.localized("Turn on full trust for “SEUsign Local CA”, then come back here.")
					)
				}

				Section {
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
						UIApplication.openApp(with: "com.apple.Preferences")
					} label: {
						Label(.localized("Open Settings"), systemImage: "gear")
					}
					Button {
						Task { await _checkTrust() }
					} label: {
						Label(.localized("Check Again"), systemImage: "arrow.clockwise")
					}
				} footer: {
					Text(.localized("Install the profile, turn on full trust, then install the app again. If you would rather not trust a certificate, switch Server Type to Semi Local in Installation settings. On iOS 18 and later, iOS also requires entitlements a sideloaded build does not have, so Fully Local cannot start there at all."))
				}
			}
			.toolbar {
				ToolbarItem(placement: .navigationBarTrailing) {
					Button(.localized("Done")) { _dismiss() }
				}
			}
		}
		.task { await _checkTrust() }
		.onChange(of: _scenePhase) { phase in
			guard phase == .active else { return }
			Task { await _checkTrust() }
		}
	}

	@ViewBuilder
	private func _step(_ number: Int, _ title: String, _ detail: String) -> some View {
		VStack(alignment: .leading, spacing: 4) {
			Text("\(number). \(title)")
				.font(.subheadline.weight(.semibold))
			Text(detail)
				.font(.footnote)
				.foregroundStyle(.secondary)
		}
		.padding(.vertical, 2)
	}

	private func _checkTrust() async {
		let trusted = await Task.detached(priority: .userInitiated) {
			LocalCertificateAuthority.isTrusted()
		}.value
		withAnimation(.easeInOut) { _isTrusted = trusted }
	}
}
