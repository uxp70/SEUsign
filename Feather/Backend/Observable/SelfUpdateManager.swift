//
//  SelfUpdateManager.swift
//  Feather
//
//  Checks the app's own repository for a newer SEUsign build, re-signs it
//  with the certificate that signed the copy on this device, and hands it to
//  the regular install screen so iOS shows its normal install prompt.
//

import Foundation
import Combine
import Security
import UIKit
import CoreData
import NimbleExtensions
import OSLog

@MainActor
final class SelfUpdateManager: ObservableObject {
	static let shared = SelfUpdateManager()

	struct AvailableUpdate {
		let version: String
		/// The bundle identifier the repository publishes, which is the
		/// original SEUsign identifier even when this copy was signed with a
		/// PPQ suffix.
		let bundleIdentifier: String
		let downloadURL: URL
	}

	enum Stage: Equatable {
		case idle
		case downloading
		case preparing
	}

	/// Set when a newer version is published in the app's own repository.
	private(set) var availableUpdate: AvailableUpdate?
	/// Set while the update is being downloaded and signed.
	@Published private(set) var stage: Stage = .idle
	private(set) var isChecking = false
	/// True while the Settings check button is running.
	@Published private(set) var isCheckingForUpdates = false
	/// The signed update, handed to `InstallPreviewView` by the root view.
	@Published var appToInstall: AnyApp?

	private static let releaseAPIURL = URL(
		string: "https://api.github.com/repos/uxp70/SEUsign/releases/latest"
	)!
	/// Used when the releases API refuses the request, which it does after a
	/// few unauthenticated checks from the same address.
	private static let repositoryURL = URL(
		string: "https://raw.githubusercontent.com/uxp70/SEUsign/main/app-repo.json"
	)!
	/// The identifier the releases are built with. A copy signed with PPQ
	/// protection carries a suffix on top of it.
	private static let canonicalBundleIdentifier = "thewonderofyou.Feather"
	private static let lastCheckKey = "seusign.selfUpdate.lastCheckDate"
	/// The signed copy only exists so the installer can serve it. Its UUID
	/// is remembered so the next launch can remove it instead of leaving a
	/// fresh copy of the app in the Library after every update.
	private static let pendingCleanupKey = "seusign.selfUpdate.pendingCleanupUUID"
	private static let checkInterval: TimeInterval = 60 * 60 * 12

	/// The releases are iOS packages; the Mac Catalyst build has its own zip
	/// and cannot install them.
	private static var isSupportedPlatform: Bool {
#if targetEnvironment(macCatalyst)
		false
#else
		true
#endif
	}

	private var _isInstalling = false
	private var _dismissedVersion: String?

	var currentVersion: String { Bundle.main.version }

	private init() {}

	// MARK: - Checking

	/// Checks at most once every 12 hours, so a normal launch does not hit
	/// the network every time the app comes back to the foreground.
	func checkIfNeeded() async {
		_cleanUpPendingSignedCopy()

		if
			let lastCheck = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date,
			Date().timeIntervalSince(lastCheck) < Self.checkInterval
		{
			return
		}

		await check()
	}

	func check() async {
		guard Self.isSupportedPlatform else { return }
		guard !isChecking, !_isInstalling, stage == .idle else { return }

		isChecking = true
		var didPrompt = false
		var didCheck = false
		defer {
			isChecking = false
			// If an update was found but a sheet kept the prompt from
			// appearing, leave the check unthrottled so returning to the app
			// can ask again instead of waiting another 12 hours. A check that
			// never reached the server does not count, so the next launch
			// tries again.
			if didCheck, didPrompt || availableUpdate == nil {
				UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
			}
		}

		let release: GitHubRelease
		do {
			release = try await _fetchLatestRelease()
			didCheck = true
		} catch {
			Logger.misc.error("Self update check failed: \(error.localizedDescription)")
			return
		}

		guard
			let asset = release.ipaAsset,
			release.version.compare(currentVersion, options: .numeric) == .orderedDescending,
			release.version != _dismissedVersion
		else {
			return
		}

		availableUpdate = AvailableUpdate(
			version: release.version,
			bundleIdentifier: Self.canonicalBundleIdentifier,
			downloadURL: asset.browserDownloadURL
		)
		didPrompt = _presentUpdatePrompt()
	}

	/// Runs an unthrottled check and says what happened, for the Settings
	/// button. Bypasses the 12 hour limit and an earlier "Later".
	func checkForUpdatesManually() async {
		guard Self.isSupportedPlatform else {
			UIAlertController.showAlertWithOk(
				title: .localized("Updates Unavailable"),
				message: .localized("The Mac Catalyst build uses its own zip and cannot install the iOS update.")
			)
			return
		}

		guard !isChecking, !isCheckingForUpdates, !_isInstalling, stage == .idle else { return }

		isCheckingForUpdates = true
		isChecking = true
		_cleanUpPendingSignedCopy()
		defer {
			isChecking = false
			isCheckingForUpdates = false
		}

		do {
			let release = try await _fetchLatestRelease()

			guard let asset = release.ipaAsset else {
				throw SelfUpdateError.noReleaseAsset
			}

			guard release.version.compare(currentVersion, options: .numeric) == .orderedDescending else {
				UIAlertController.showAlertWithOk(
					title: .localized("You're Up to Date"),
					message: .localized(
						"SEUsign %@ is the latest version.",
						arguments: currentVersion
					)
				)
				return
			}

			_dismissedVersion = nil
			availableUpdate = AvailableUpdate(
				version: release.version,
				bundleIdentifier: Self.canonicalBundleIdentifier,
				downloadURL: asset.browserDownloadURL
			)

			if !_presentUpdatePrompt() {
				UIAlertController.showAlertWithOk(
					title: .localized("Update Available"),
					message: .localized(
						"SEUsign %@ is available. Close any open sheet and check again, or return to the app to install it.",
						arguments: release.version
					)
				)
			}
		} catch {
			Logger.misc.error("Manual self update check failed: \(error.localizedDescription)")
			UIAlertController.showAlertWithOk(
				title: .localized("Update Check Failed"),
				message: error.localizedDescription
			)
		}
	}

	/// Tries again when a check found an update but a sheet was in the way.
	func presentPendingUpdatePrompt() {
		guard availableUpdate != nil else { return }
		_presentUpdatePrompt()
	}

	/// The releases API is the first choice; the repository file is the
	/// fallback because the API refuses unauthenticated clients after a
	/// handful of checks from the same address.
	private func _fetchLatestRelease() async throws -> GitHubRelease {
		do {
			return try await _fetchGitHubRelease()
		} catch {
			Logger.misc.error("Release API failed, trying app-repo.json: \(error.localizedDescription)")
			return try await _fetchRepositoryRelease()
		}
	}

	private func _fetchGitHubRelease() async throws -> GitHubRelease {
		var request = URLRequest(url: Self.releaseAPIURL)
		request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
		request.timeoutInterval = 20

		let (data, response) = try await URLSession.shared.data(for: request)
		guard let response = response as? HTTPURLResponse else {
			throw SelfUpdateError.checkFailed(nil)
		}
		guard response.statusCode == 200 else {
			throw SelfUpdateError.checkFailed(response.statusCode)
		}
		return try JSONDecoder().decode(GitHubRelease.self, from: data)
	}

	private func _fetchRepositoryRelease() async throws -> GitHubRelease {
		var request = URLRequest(url: Self.repositoryURL)
		request.timeoutInterval = 20

		let (data, response) = try await URLSession.shared.data(for: request)
		guard
			let response = response as? HTTPURLResponse,
			response.statusCode == 200
		else {
			throw SelfUpdateError.checkFailed((response as? HTTPURLResponse)?.statusCode)
		}

		let repository = try JSONDecoder().decode(RepositoryFile.self, from: data)
		guard let latest = repository.apps.first?.versions.first else {
			throw SelfUpdateError.noReleaseAsset
		}

		return GitHubRelease(
			tagName: latest.version,
			assets: [
				GitHubRelease.Asset(name: "SEUsign.ipa", browserDownloadURL: latest.downloadURL)
			]
		)
	}

	@discardableResult
	private func _presentUpdatePrompt(attempt: Int = 0) -> Bool {
		guard let update = availableUpdate else { return false }
		guard UIApplication.shared.applicationState == .active else { return false }

		// The install screen is a sheet on the root view. Presenting it while
		// another sheet or alert is up would fail, and the signed copy would
		// be left with no way to install, so wait for a clear screen.
		guard _canPresentUpdatePrompt else {
			guard attempt < 60 else { return false }
			Task { @MainActor [weak self] in
				try? await Task.sleep(nanoseconds: 1_000_000_000)
				self?._presentUpdatePrompt(attempt: attempt + 1)
			}
			return false
		}

		let install = UIAlertAction(title: .localized("Install"), style: .default) { [weak self] _ in
			Task { @MainActor in
				// Let the alert finish dismissing; the install can present an
				// alert of its own (a missing or expired certificate).
				try? await Task.sleep(nanoseconds: 350_000_000)
				await self?.install(update)
			}
		}
		let later = UIAlertAction(title: .localized("Later"), style: .cancel) { [weak self] _ in
			self?._dismissedVersion = update.version
			self?.availableUpdate = nil
		}

		UIAlertController.showAlert(
			title: .localized("Update Available"),
			message: .localized(
				"SEUsign %@ is available. Install it now? It keeps the same bundle identifier and is signed with the certificate that signed this copy, so iOS installs it over the app you have. SEUsign closes while iOS installs it.",
				arguments: update.version
			),
			actions: [install, later]
		)
		return true
	}

	/// True when no sheet or alert is in front, so the root can present the
	/// install sheet cleanly.
	private var _canPresentUpdatePrompt: Bool {
		if UIApplication.topViewController() is UIAlertController {
			return false
		}

		guard
			let root = UIApplication.shared.connectedScenes
				.compactMap({ ($0 as? UIWindowScene)?.keyWindow })
				.first?.rootViewController
		else {
			return true
		}
		return root.presentedViewController == nil
	}

	// MARK: - Installing

	func install(_ update: AvailableUpdate? = nil) async {
		guard Self.isSupportedPlatform else { return }
		guard let update = update ?? availableUpdate, !_isInstalling else { return }
		guard let identity = _identityForUpdate() else { return }
		let certificate = identity.certificate

		_isInstalling = true
		availableUpdate = nil
		stage = .downloading

		var downloadedIPA: URL?
		var unsignedUUID: String?

		defer {
			_cleanUp(downloadedIPA: downloadedIPA, unsignedUUID: unsignedUUID)
			stage = .idle
			_isInstalling = false
		}

		do {
			let ipa = try await _download(update.downloadURL)
			downloadedIPA = ipa

			stage = .preparing
			let package = try await _preparePackage(
				at: ipa,
				publishedIdentifier: update.bundleIdentifier
			)
			unsignedUUID = package.uuid

			let signed = try await FR.signPackageFile(
				package,
				using: _signingOptions(),
				icon: nil,
				certificate: certificate,
				provisionURL: identity.provisionURL
			)

			try _verifyReplacement(with: signed)

			if let signedUUID = signed.uuid {
				_rememberSignedCopy(signedUUID)
			}
			appToInstall = AnyApp(base: signed)
		} catch {
			let retry = UIAlertAction(title: .localized("Try Again"), style: .default) { [weak self] _ in
				Task { @MainActor in
					// Let the failure alert finish dismissing before a retry
					// can present another one.
					try? await Task.sleep(nanoseconds: 350_000_000)
					await self?.install(update)
				}
			}
			UIAlertController.showAlertWithCancel(
				title: .localized("Update Failed"),
				message: error.localizedDescription,
				style: .alert,
				actions: [retry]
			)
		}
	}

	private func _download(_ url: URL) async throws -> URL {
		let (temporaryURL, response) = try await URLSession.shared.download(from: url)

		guard
			let response = response as? HTTPURLResponse,
			(200..<300).contains(response.statusCode)
		else {
			throw SelfUpdateError.downloadFailed
		}

		let destination = FileManager.default.temporaryDirectory
			.appendingPathComponent("SEUsignUpdate-\(UUID().uuidString).ipa")

		try? FileManager.default.removeItem(at: destination)
		try FileManager.default.moveItem(at: temporaryURL, to: destination)
		return destination
	}

	private func _preparePackage(
		at ipaURL: URL,
		publishedIdentifier: String
	) async throws -> SelfUpdatePackage {
		let handler = AppFileHandler(file: ipaURL)

		do {
			try await handler.copy()
			try await handler.extract()
			try await handler.move()
		} catch {
			try? await handler.clean()
			try? FileManager.default.removeItem(at: FileManager.default.unsigned(handler.uuid))
			throw error
		}

		try? await handler.clean()

		guard
			let appURL = FileManager.default.getPath(
				in: FileManager.default.unsigned(handler.uuid),
				for: "app"
			),
			let bundle = Bundle(url: appURL),
			let identifier = bundle.bundleIdentifier,
			let currentIdentifier = Bundle.main.bundleIdentifier
		else {
			try? FileManager.default.removeItem(at: FileManager.default.unsigned(handler.uuid))
			throw SelfUpdateError.invalidPackage
		}

		// The downloaded file has to be the app that is running. Without this
		// a broken or malicious repository could make the updater install a
		// different app over SEUsign. The published identifier is accepted
		// too, because a PPQ protected copy carries a suffix on top of it.
		let isCurrent = identifier.caseInsensitiveCompare(currentIdentifier) == .orderedSame
		let isPublished = identifier.caseInsensitiveCompare(publishedIdentifier) == .orderedSame
		guard isCurrent || isPublished else {
			try? FileManager.default.removeItem(at: FileManager.default.unsigned(handler.uuid))
			throw SelfUpdateError.wrongBundle
		}

		return SelfUpdatePackage(
			name: Bundle.main.name,
			version: bundle.version,
			identifier: identifier,
			date: Date(),
			icon: bundle.iconFileName,
			uuid: handler.uuid,
			source: nil,
			isSigned: false
		)
	}

	private func _signingOptions() -> Options {
		var options = Options.defaultOptions

		// Keep the identity of the installed app: an update must land on the
		// same bundle identifier, and PPQ protection must not add a suffix
		// that would install a second copy next to it.
		options.appIdentifier = Bundle.main.bundleIdentifier
		options.appName = Bundle.main.name
		options.ppqProtection = false
		options.signingOption = .default
		options.post_installAppAfterSigned = false
		options.post_deleteAppAfterSigned = false

		return options
	}

	/// The certificate that signed the copy on this device is the only one
	/// iOS accepts for an update. The app bundle's own provisioning profile
	/// records it, so match that first, then the profile's team. Only when
	/// the profile cannot be read does it fall back to the selected
	/// certificate.
	///
	/// The update is signed with that profile as well, so it keeps the exact
	/// signing identity iOS has already verified for this app. A different
	/// certificate or profile is checked by Apple from scratch on first
	/// launch, which is what makes a fresh install show “Unable to Verify
	/// App” on a device that blocks those checks.
	private func _identityForUpdate() -> (certificate: CertificatePair, provisionURL: URL?)? {
		let certificates = Storage.shared.getAllCertificates()

		guard !certificates.isEmpty else {
			_showNoCertificate()
			return nil
		}

		// An expired exact match must not hide a valid certificate from the
		// same team, so match among the usable certificates only.
		let now = Date()
		let usable = certificates.filter { certificate in
			certificate.expiration.map { $0 > now } ?? true
		}

		guard !usable.isEmpty else {
			UIAlertController.showAlertWithOk(
				title: .localized("Certificate Expired"),
				message: .localized("The certificate that would sign this update has expired, so iOS would refuse to install it. Import a valid certificate in Settings › Certificates and try again.")
			)
			return nil
		}

		let profileURL = _embeddedProfileURL()
		let profile = profileURL.flatMap { CertificateReader($0).decoded }
		let match: CertificatePair?
		var matchedProfileURL: URL?

		if let profile, let profileURL {
			// The profile on the running copy names the certificate iOS will
			// accept. Without it there is no point in downloading and signing
			// an update iOS would refuse, so do not fall back to another team.
			if let exact = _certificate(matching: profile, among: usable) {
				match = exact
				matchedProfileURL = profileURL
			} else if
				let team = profile.TeamIdentifier.first,
				let sameTeam = usable.first(where: {
					Storage.shared.getProvisionFileDecoded(for: $0)?.TeamIdentifier.first == team
				})
			{
				match = sameTeam
			} else {
				match = nil
			}
		} else {
			let selected = UserDefaults.standard.integer(forKey: "seusign.selectedCert")
			if
				certificates.indices.contains(selected),
				let expiration = certificates[selected].expiration,
				expiration <= now
			{
				match = usable.first
			} else if certificates.indices.contains(selected) {
				match = certificates[selected]
			} else {
				match = usable.first
			}
		}

		guard let match else {
			_showNoCertificate()
			return nil
		}

		return (match, matchedProfileURL)
	}

	/// Matches the certificate whose own bytes the profile lists. The profile
	/// stored next to an imported certificate can be replaced or fetched
	/// again, so its UUID alone does not prove it is the identity that signed
	/// this copy; the certificate bytes do.
	private func _certificate(
		matching profile: Certificate,
		among usable: [CertificatePair]
	) -> CertificatePair? {
		if let leaves = profile.DeveloperCertificates, !leaves.isEmpty {
			for certificate in usable {
				if let leaf = _leafCertificate(of: certificate), leaves.contains(leaf) {
					return certificate
				}
			}
		}

		return usable.first(where: {
			Storage.shared.getProvisionFileDecoded(for: $0)?.UUID == profile.UUID
		})
	}

	/// The DER certificate inside an imported p12, to compare with the ones
	/// the running copy's profile lists.
	private func _leafCertificate(of certificate: CertificatePair) -> Data? {
		guard
			let url = Storage.shared.getFile(.certificate, from: certificate),
			let data = try? Data(contentsOf: url)
		else {
			return nil
		}

		var items: CFArray?
		let options = [
			kSecImportExportPassphrase as String: certificate.password ?? ""
		] as CFDictionary

		guard
			SecPKCS12Import(data as CFData, options, &items) == errSecSuccess,
			let imported = items as? [[String: Any]],
			let value = imported.first?[kSecImportItemIdentity as String]
		else {
			return nil
		}

		var leaf: SecCertificate?
		guard
			SecIdentityCopyCertificate(value as! SecIdentity, &leaf) == errSecSuccess,
			let leaf
		else {
			return nil
		}

		return SecCertificateCopyData(leaf) as Data
	}

	private func _embeddedProfileURL() -> URL? {
		Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
	}

	private func _embeddedProfile() -> Certificate? {
		guard
			let url = _embeddedProfileURL(),
			let profile = CertificateReader(url).decoded
		else {
			return nil
		}
		return profile
	}

	/// iOS only installs an update that is signed for the same team as the
	/// installed app. Say so before the install prompt instead of letting
	/// iOS fall over it silently.
	private func _verifyReplacement(with signed: Signed) throws {
		guard
			let currentProfile = _embeddedProfile(),
			let certificate = Storage.shared.getCertificate(from: signed),
			let newProfile = Storage.shared.getProvisionFileDecoded(for: certificate),
			let currentTeam = currentProfile.TeamIdentifier.first,
			let newTeam = newProfile.TeamIdentifier.first
		else {
			return
		}

		guard newTeam == currentTeam else {
			Storage.shared.deleteApp(for: signed)
			throw SelfUpdateError.differentTeam
		}
	}

	private func _showNoCertificate() {
		UIAlertController.showAlertWithOk(
			title: .localized("No Certificate"),
			message: .localized("SEUsign signs an update with the certificate that signed the copy on this device, because iOS only accepts an update from the same team. Import that certificate in Settings › Certificates, then try again.")
		)
	}

	private func _rememberSignedCopy(_ uuid: String) {
		let defaults = UserDefaults.standard

		// A failed attempt can leave the previous signed copy behind. It has
		// served its purpose, so remove it before remembering the new one.
		if
			let previous = defaults.string(forKey: Self.pendingCleanupKey),
			previous != uuid,
			let record = Storage.shared.getSignedApp(uuid: previous)
		{
			Storage.shared.deleteApp(for: record)
		}

		defaults.set(uuid, forKey: Self.pendingCleanupKey)
	}

	/// Removes the signed copy that a previous update used to install itself.
	/// Skipped while an install is on screen: the installer may still be
	/// copying the app out of that directory.
	private func _cleanUpPendingSignedCopy() {
		guard stage == .idle, !_isInstalling, appToInstall == nil else { return }

		let defaults = UserDefaults.standard
		guard let uuid = defaults.string(forKey: Self.pendingCleanupKey) else { return }

		if let record = Storage.shared.getSignedApp(uuid: uuid) {
			Storage.shared.deleteApp(for: record)
		}
		defaults.removeObject(forKey: Self.pendingCleanupKey)
	}

	private func _cleanUp(downloadedIPA: URL?, unsignedUUID: String?) {
		if let downloadedIPA {
			try? FileManager.default.removeItem(at: downloadedIPA)
		}
		if let unsignedUUID {
			try? FileManager.default.removeItem(at: FileManager.default.unsigned(unsignedUUID))
		}
	}
}

// MARK: - Models
private struct RepositoryFile: Decodable {
	struct App: Decodable {
		let versions: [Version]
	}

	struct Version: Decodable {
		let version: String
		let downloadURL: URL
	}

	let apps: [App]
}

private struct GitHubRelease: Decodable {
	struct Asset: Decodable {
		let name: String
		let browserDownloadURL: URL

		enum CodingKeys: String, CodingKey {
			case name
			case browserDownloadURL = "browser_download_url"
		}
	}

	let tagName: String
	let assets: [Asset]

	enum CodingKeys: String, CodingKey {
		case tagName = "tag_name"
		case assets
	}

	var version: String {
		tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
	}

	var ipaAsset: Asset? {
		assets.first(where: {
			$0.name.lowercased().hasSuffix(".ipa") &&
			$0.name.localizedCaseInsensitiveContains("SEUsign")
		}) ?? assets.first(where: {
			$0.name.lowercased().hasSuffix(".ipa")
		})
	}
}

private struct SelfUpdatePackage: AppInfoPresentable {
	var name: String?
	var version: String?
	var identifier: String?
	var date: Date?
	var icon: String?
	var uuid: String?
	var source: URL?
	var isSigned: Bool
}

private enum SelfUpdateError: LocalizedError {
	case checkFailed(Int?)
	case noReleaseAsset
	case downloadFailed
	case invalidPackage
	case wrongBundle
	case differentTeam

	var errorDescription: String? {
		switch self {
		case .checkFailed(let status):
			if status == 403 || status == 429 {
				return "The update check was refused by GitHub (HTTP \(status ?? 0)). This is usually its request limit for unauthenticated clients; try again in a little while."
			}
			if let status {
				return "GitHub returned HTTP \(status) when checking for updates."
			}
			return "The update server could not be reached. Check your connection and try again."
		case .noReleaseAsset:
			return "The latest release does not contain an iOS package to install."
		case .downloadFailed:
			return "The update could not be downloaded. Check your connection and try again."
		case .invalidPackage:
			return "The downloaded update is not a valid app package."
		case .wrongBundle:
			return "The downloaded file is not SEUsign. The update was cancelled so it cannot replace this app."
		case .differentTeam:
			return "iOS only installs an update signed by the same team as the app you have. The certificate in Settings does not match the one that signed this copy, so the update was not installed."
		}
	}
}
