//
//  InstallPreview.swift
//  Feather
//
//  Created by samara on 22.04.2025.
//

import SwiftUI
import NimbleViews
import IDeviceSwift
import OSLog

// MARK: - View
struct InstallPreviewView: View {
	@Environment(\.dismiss) var dismiss

	@AppStorage("SEUsign.useShareSheetForArchiving") private var _useShareSheet: Bool = false
	@AppStorage("SEUsign.installationMethod") private var _installationMethod: Int = 0
	@AppStorage("SEUsign.serverMethod") private var _serverMethod: Int = 1
	@AppStorage("SEUsign.ipFix") private var _ipFix: Bool = true
	@State private var _isWebviewPresenting = false
	@State private var progressTask: Task<Void, Never>?
	@State private var _stallTask: Task<Void, Never>?
	@State private var _didConfirmRevokedCertificate = false
	@State private var _isRevokedWarningPresented = false
	
	var app: AppInfoPresentable
	@StateObject var viewModel: InstallerStatusViewModel
	@StateObject var installer: ServerInstaller
	
	@State var isSharing: Bool
	/// The self updater installs a new copy of the running app on purpose, so
	/// the "cannot update with itself" guard does not apply to it.
	@State var isSelfUpdate: Bool
	
	init(app: AppInfoPresentable, isSharing: Bool = false, isSelfUpdate: Bool = false) {
		self.app = app
		self.isSharing = isSharing
		self.isSelfUpdate = isSelfUpdate
		let viewModel = InstallerStatusViewModel(isIdevice: UserDefaults.standard.integer(forKey: "SEUsign.installationMethod") == 1)
		self._viewModel = StateObject(wrappedValue: viewModel)
		self._installer = StateObject(wrappedValue: ServerInstaller(app: app, viewModel: viewModel))
	}
	
	// MARK: Body
	var body: some View {
		let cornerRadius = {
			if #available(iOS 26.0, *) {
				28.0
			} else {
				10.5
			}
		}()
		
		ZStack {
			InstallProgressView(app: app, viewModel: viewModel)
			_status()
			_button()
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
		.background(Color(UIColor.secondarySystemBackground))
		.cornerRadius(cornerRadius)
		.padding()
		.sheet(isPresented: $_isWebviewPresenting) {
			SafariRepresentableView(url: installer.pageEndpoint).ignoresSafeArea()
		}
		.onChange(of: _isWebviewPresenting) { presenting in
			_webviewDismissed(presenting)
		}
		.onReceive(viewModel.$status) { newStatus in
			if _installationMethod == 0 {
				if case .ready = newStatus {
					if _serverMethod == 0 {
						UIApplication.shared.open(URL(string: installer.iTunesLink)!)
					} else if _serverMethod == 1 {
						_isWebviewPresenting = true
					}
				}
				
				if case .sendingPayload = newStatus, _serverMethod == 1 {
					_isWebviewPresenting = false
				}
				
				if case .installing = newStatus {
					if progressTask == nil {
						progressTask = startInstallProgressPolling(
							bundleID: app.identifier!,
							viewModel: viewModel
						)
					}
				}
				
				_watchForStall(newStatus)
			}
		}
		.onAppear(perform: _install)
		
		#if !targetEnvironment(macCatalyst)
		.onAppear {
			BackgroundAudioManager.shared.start()
		}
		#endif
		
		.onDisappear {
			progressTask?.cancel()
			progressTask = nil
			_stallTask?.cancel()
			_stallTask = nil
			
			#if !targetEnvironment(macCatalyst)
			BackgroundAudioManager.shared.stop()
			#endif
		}
		.alert(
			.localized("Certificate Is Revoked"),
			isPresented: $_isRevokedWarningPresented
		) {
			Button(.localized("Cancel"), role: .cancel) { dismiss() }
			Button(.localized("Install Anyway"), role: .destructive) {
				_didConfirmRevokedCertificate = true
				_install()
			}
		} message: {
			Text(.localized("The certificate that signed this app is marked as revoked, so iOS may refuse to open it and show “Unable to Verify App”. Some devices still open it, for example when a DNS filter blocks Apple's revocation check."))
		}
	}
	
	@ViewBuilder
	private func _status() -> some View {
		Label(viewModel.statusLabel, systemImage: viewModel.statusImage)
			.padding()
			.labelStyle(.titleAndIcon)
			.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
			.animation(.smooth, value: viewModel.statusImage)
	}
	
	@ViewBuilder
	private func _button() -> some View {
		ZStack {
			if viewModel.isCompleted {
				Button {
					UIApplication.openApp(with: app.identifier ?? "")
				} label: {
					NBButton("Open", systemImage: "", style: .text)
				}
				.padding()
				.compatTransition()
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
		.animation(.easeInOut(duration: 0.3), value: viewModel.isCompleted)
	}
	
	private func _install() {
		guard isSharing || isSelfUpdate || app.identifier != Bundle.main.bundleIdentifier! || _installationMethod == 1 else {
			UIAlertController.showAlertWithOk(
				title: .localized("Install"),
				message: .localized("You cannot update ‘%@‘ with itself, please use an alternative tool to update it.", arguments: Bundle.main.name)
			)
			return
		}
		
		// A revoked certificate can still work on a device that cannot reach
		// Apple's revocation check, so only warn here and let the install
		// continue when the user says so.
		if
			!isSharing,
			!_didConfirmRevokedCertificate,
			Storage.shared.getCertificate(from: app)?.revoked == true
		{
			_isRevokedWarningPresented = true
			return
		}
		
		// Fully Local serves the manifest over HTTPS from this device. iOS
		// only accepts that once the local certificate is trusted, and
		// without checking first the screen just sits on Ready.
		guard !isSharing, _installationMethod == 0, _serverMethod == 0 else {
			_startInstall()
			return
		}
		
		// From iOS 18 on, a sideloaded app cannot open itms-services itself
		// for a local manifest at all: no certificate makes that allowed.
		if #available(iOS 18.0, *) {
			viewModel.status = .broken(NSError(
				domain: "SEUsign.installationMethod",
				code: 2,
				userInfo: [NSLocalizedDescriptionKey: String.localized("Fully Local cannot start an install on iOS 18 or later.")]
			))
			_showFullyLocalUnsupported()
			return
		}
		
		Task.detached(priority: .userInitiated) {
			let trusted = LocalCertificateAuthority.isTrusted()
			await MainActor.run {
				if trusted {
					_startInstall()
				} else {
					_showUntrustedCertificate()
				}
			}
		}
	}
	
	private func _startInstall() {
		// Nothing is served until the server is running, and the page below
		// would open onto a dead port if it failed, so start it here.
		if !isSharing && _installationMethod == 0 && !installer.isStarted {
			do {
				try installer.start()
			} catch {
				viewModel.status = .broken(error)
				_showServerDidNotStart()
				return
			}
		}
		
		Task.detached {
			do {
				let handler = await ArchiveHandler(app: app, viewModel: viewModel)
				try await handler.move()
				
				let packageUrl = try await handler.archive()
				
				if await !isSharing {
					if await _installationMethod == 0 {
						await MainActor.run {
							installer.packageUrl = packageUrl
							viewModel.status = .ready
						}
						
						if case .installing = await viewModel.status {
							let task = await startInstallProgressPolling(
								bundleID: app.identifier!,
								viewModel: viewModel
							)

							await MainActor.run {
								progressTask = task
							}
						}
					} else if await _installationMethod == 1 {
						let handler = await InstallationProxy(viewModel: viewModel)
						try await handler.install(at: packageUrl, suspend: app.identifier == Bundle.main.bundleIdentifier!)
					}
				} else {
					let package = try await handler.moveToArchive(packageUrl, shouldOpen: !_useShareSheet)
					
					if await !_useShareSheet {
						await MainActor.run {
							dismiss()
						}
					} else {
						if let package {
							await MainActor.run {
								dismiss()
								UIActivityViewController.show(activityItems: [package])
							}
						}
					}
				}
			} catch {
				await progressTask?.cancel()
				
				await MainActor.run {
					UIAlertController.showAlertWithOk(
						title: .localized("Install"),
						message: String(describing: error),
						action: {
							HeartbeatManager.shared.start(true)
							dismiss()
						}
					)
				}
			}
		}
	}
	
	/// iOS takes over after the install link opens. If it comes back without
	/// asking for the manifest, nothing on this screen would ever change, so
	/// say what happened instead of leaving it on Ready forever.
	private func _watchForStall(_ status: InstallerStatusViewModel.InstallerStatus) {
		_stallTask?.cancel()
		_stallTask = nil
		
		guard _installationMethod == 0 else { return }
		
		let limit: Int
		switch status {
		case .ready, .sendingManifest:
			limit = 15
		case .sendingPayload:
			limit = 90
		default:
			return
		}
		
		_stallTask = Task { @MainActor in
			var activeSeconds = 0
			while activeSeconds < limit {
				try? await Task.sleep(nanoseconds: 1_000_000_000)
				if Task.isCancelled { return }
				
				switch viewModel.status {
				case .ready, .sendingManifest, .sendingPayload:
					// The Safari sheet and the install prompt keep the user
					// away from this screen, so only count time spent here.
					if UIApplication.shared.applicationState == .active && !_isWebviewPresenting {
						activeSeconds += 1
					}
				default:
					return
				}
			}
			
			guard !Task.isCancelled else { return }
			var payloadStalled = false
			if case .sendingPayload = viewModel.status { payloadStalled = true }
			_showInstallNotStarting(payloadStalled: payloadStalled)
		}
	}
	
	/// If the Safari sheet closes while iOS still has not asked for the
	/// manifest, the install never started. Say so instead of sitting on Ready.
	private func _webviewDismissed(_ presenting: Bool) {
		guard !presenting, _installationMethod == 0, _serverMethod == 1 else { return }
		switch viewModel.status {
		case .ready, .sendingManifest:
			break
		default:
			return
		}
		
		_stallTask?.cancel()
		_stallTask = Task { @MainActor in
			try? await Task.sleep(nanoseconds: 8_000_000_000)
			guard !Task.isCancelled else { return }
			guard !_isWebviewPresenting, UIApplication.shared.applicationState == .active else { return }
			switch viewModel.status {
			case .ready, .sendingManifest:
				_showInstallNotStarting(payloadStalled: false)
			default:
				return
			}
		}
	}
	
	private func _showServerDidNotStart() {
		var actions: [UIAlertAction] = [
			UIAlertAction(title: .localized("Cancel"), style: .cancel) { _ in dismiss() },
			UIAlertAction(title: .localized("Try Again"), style: .default) { _ in
				_install()
			}
		]
		
		if _serverMethod == 0 {
			actions.insert(UIAlertAction(title: .localized("Use Semi Local"), style: .default) { _ in
				_switchToSemiLocal()
			}, at: 1)
		}
		
		var message = String.localized("SEUsign could not start the local server that serves the app, so iOS has nothing to download yet. Try again, and restart SEUsign if it keeps happening.")
		if let error = installer.startupError {
			message += "\n\n" + String(describing: error)
		}
		
		UIAlertController.showAlert(
			title: .localized("Install Server Did Not Start"),
			message: message,
			actions: actions
		)
	}
	
	private func _showUntrustedCertificate() {
		viewModel.status = .broken(NSError(
			domain: "SEUsign.localCertificate",
			code: 1,
			userInfo: [NSLocalizedDescriptionKey: String.localized("The local certificate is not trusted.")]
		))
		
		UIAlertController.showAlert(
			title: .localized("Local Certificate Not Trusted"),
			message: .localized("Fully Local installs need SEUsign’s own certificate, and iOS does not trust it yet. Install the certificate profile, turn on full trust for “SEUsign Local CA” in Settings › General › About › Certificate Trust Settings, then install again.\n\nSemi Local needs no certificate and works without this setup."),
			actions: [
				UIAlertAction(title: .localized("Cancel"), style: .cancel) { _ in dismiss() },
				UIAlertAction(title: .localized("Use Semi Local"), style: .default) { _ in
					_switchToSemiLocal()
				},
				UIAlertAction(title: .localized("Install Certificate Profile"), style: .default) { _ in
					dismiss()
					Task { @MainActor in
						try? await Task.sleep(nanoseconds: 600_000_000)
						try? LocalCertificateAuthority.openProfile()
					}
				}
			]
		)
	}
	
	private func _showFullyLocalUnsupported() {
		UIAlertController.showAlert(
			title: .localized("Fully Local Is Not Available"),
			message: .localized("On iOS 18 and later, iOS only lets an app start a local install when it carries entitlements this build does not have. Semi Local needs no certificate and works here: the app is still served from this device, and iOS gets only the install manifest from an HTTPS host."),
			actions: [
				UIAlertAction(title: .localized("Cancel"), style: .cancel) { _ in dismiss() },
				UIAlertAction(title: .localized("Use Semi Local"), style: .default) { _ in
					_switchToSemiLocal()
				}
			]
		)
	}
	
	private func _showInstallNotStarting(payloadStalled: Bool = false) {
		var actions: [UIAlertAction] = [
			UIAlertAction(title: .localized("Cancel"), style: .cancel) { _ in dismiss() },
			UIAlertAction(title: .localized("Try Again"), style: .default) { _ in
				dismiss()
				Task { @MainActor in
					try? await Task.sleep(nanoseconds: 600_000_000)
					UIAlertController.showAlertWithOk(
						title: .localized("Install"),
						message: .localized("Tap the app in Library again to install it.")
					)
				}
			}
		]
		
		if _serverMethod == 0 {
			actions.insert(
				UIAlertAction(title: .localized("Use Semi Local"), style: .default) { _ in
					_switchToSemiLocal()
				},
				at: 1
			)
		}
		
		UIAlertController.showAlert(
			title: .localized("Install Did Not Start"),
			message: payloadStalled
				? .localized("iOS started downloading the app but never finished. The install may have been cancelled, or SEUsign stopped while it was serving the app. Try again and keep SEUsign open until the install finishes.")
				: .localized("The app is packaged and ready, but iOS never asked for it. The install prompt may have been dismissed, or the install server could not be reached. Try again."),
			actions: actions
		)
	}
	
	/// The installer's server is configured once, when the sheet is created, so
	/// changing the method here only takes effect on the next install.
	private func _switchToSemiLocal() {
		_serverMethod = 1
		_ipFix = true
		dismiss()
		
		Task { @MainActor in
			try? await Task.sleep(nanoseconds: 700_000_000)
			UIAlertController.showAlertWithOk(
				title: .localized("Semi Local"),
				message: .localized("Semi Local is selected. Tap the app in Library again to install it without a certificate.")
			)
		}
	}

	private func startInstallProgressPolling(
		bundleID: String,
		viewModel: InstallerStatusViewModel
	) -> Task<Void, Never> {

		Task.detached(priority: .background) {
			var hasStarted = false

			while !Task.isCancelled {
				let rawProgress = await UIApplication.installProgress(for: bundleID) ?? 0.0

				if rawProgress > 0 {
					hasStarted = true
				}

				let progress = await hasStarted
					? _normalizeInstallProgress(rawProgress)
					: 0.0

				Logger.misc.info("Install progress for \(bundleID): \(progress)")

				await MainActor.run {
					viewModel.installProgress = progress
				}

				if hasStarted && rawProgress == 0 {
					await MainActor.run {
						viewModel.installProgress = 1.0
						viewModel.status = .completed(.success(()))
					}
					break
				}

				try? await Task.sleep(nanoseconds: 1_000_000) // 1 ms
			}
		}
	}

	private func _normalizeInstallProgress(_ rawProgress: Double) -> Double {
		min(1.0, max(0.0, (rawProgress - 0.6) / 0.3))
	}
}
