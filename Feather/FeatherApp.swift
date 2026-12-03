//
//  FeatherApp.swift
//  Feather
//
//  Created by samara on 10.04.2025.
//

import SwiftUI
import Nuke
import IDeviceSwift
import OSLog
import AltSourceKit
import NimbleJSON

@main
struct FeatherApp: App {
	@UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
	
	let heartbeat = HeartbeatManager.shared
	
	@StateObject var downloadManager = DownloadManager.shared
	let storage = Storage.shared
	
	var body: some Scene {
		WindowGroup {
			VStack {
				DownloadHeaderView(downloadManager: downloadManager)
					.transition(.move(edge: .top).combined(with: .opacity))
				VariedTabbarView()
					.environment(\.managedObjectContext, storage.context)
					.onOpenURL(perform: _handleURL)
					.selfUpdatePrompt()
					.transition(.move(edge: .top).combined(with: .opacity))
			}
			.animation(.smooth, value: downloadManager.manualDownloads.description)
			.background(AppBackdropView())
			.onReceive(NotificationCenter.default.publisher(for: .heartbeatInvalidHost)) { _ in
				DispatchQueue.main.async {
					UIAlertController.showAlertWithOk(
						title: "InvalidHostID",
						message: .localized("Your pairing file is invalid and is incompatible with your device, please import a valid pairing file.")
					)
				}
			}
			// dear god help me
			.onAppear {
				if let style = UIUserInterfaceStyle(rawValue: UserDefaults.standard.integer(forKey: "SEUsign.userInterfaceStyle")) {
					UIApplication.topViewController()?.view.window?.overrideUserInterfaceStyle = style
				}
				
				UIApplication.topViewController()?.view.window?.tintColor = UIColor(Color(hex: UserDefaults.standard.string(forKey: "SEUsign.userTintColor") ?? "#C8873A"))
			}
		}
	}
	
	private func _handleURL(_ url: URL) {
		if url.scheme == "seusign" || url.scheme == "feather" {
			/// feather://import-certificate?p12=<base64>&mobileprovision=<base64>&password=<base64>
			if url.host == "import-certificate" {
				guard
					let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
					let queryItems = components.queryItems
				else {
					return
				}
				
				func queryValue(_ name: String) -> String? {
					queryItems.first(where: { $0.name == name })?.value?.removingPercentEncoding
				}
				
				guard
					let p12Base64 = queryValue("p12"),
					let provisionBase64 = queryValue("mobileprovision"),
					let passwordBase64 = queryValue("password"),
					let passwordData = Data(base64Encoded: passwordBase64),
					let password = String(data: passwordData, encoding: .utf8)
				else {
					return
				}
				
				let generator = UINotificationFeedbackGenerator()
				generator.prepare()
				
				guard
					let p12URL = FileManager.default.decodeAndWrite(base64: p12Base64, pathComponent: ".p12"),
					let provisionURL = FileManager.default.decodeAndWrite(base64: provisionBase64, pathComponent: ".mobileprovision"),
					FR.checkPasswordForCertificate(for: p12URL, with: password, using: provisionURL)
				else {
					generator.notificationOccurred(.error)
					return
				}
				
				FR.handleCertificateFiles(
					p12URL: p12URL,
					provisionURL: provisionURL,
					p12Password: password
				) { error in
					if let error = error {
						UIAlertController.showAlertWithOk(title: .localized("Error"), message: error.localizedDescription)
					} else {
						generator.notificationOccurred(.success)
					}
				}
				
				return
			}
			/// feather://export-certificate?callback_template=<template>
			/// ?callback_template=: This is how we callback to the application requesting the certificate, this will be a url scheme
			/// 	example: livecontainer%3A%2F%2Fcertificate%3Fcert%3D%24%28BASE64_CERT%29%26password%3D%24%28PASSWORD%29
			/// 	decoded: livecontainer://certificate?cert=$(BASE64_CERT)&password=$(PASSWORD)
			/// $(BASE64_CERT) and $(PASSWORD) must be presenting in the callback template so we can replace them with the proper content
			if url.host == "export-certificate" {
				guard
					let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
				else {
					return
				}
				
				let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
				guard let callbackTemplate = queryItems["callback_template"]?.removingPercentEncoding else { return }
				
				FR.exportCertificateAndOpenUrl(using: callbackTemplate)
			}
			/// feather://source/<url>
			if let fullPath = url.validatedScheme(after: "/source/") {
				FR.handleSource(fullPath) { }
			}
			/// feather://install/<url.ipa>
			if
				let fullPath = url.validatedScheme(after: "/install/"),
				let downloadURL = URL(string: fullPath)
			{
				UIAlertController.showAlertWithCancel(
					title: .localized("Install"),
					message: .localized("Do you want to download and install this file?") + "\n\n\(downloadURL)",
					actions: [
						UIAlertAction(title: .localized("Install"), style: .default) { _ in
							_ = DownloadManager.shared.startDownload(from: downloadURL)
						}
					]
				)
			}
		} else {
			if url.pathExtension == "ipa" || url.pathExtension == "tipa" {
				if FileManager.default.isFileFromFileProvider(at: url) {
					guard url.startAccessingSecurityScopedResource() else { return }
					FR.handlePackageFile(url) { _ in }
				} else {
					FR.handlePackageFile(url) { _ in }
				}
				
				return
			}
		}
	}
}

class AppDelegate: NSObject, UIApplicationDelegate {
	func application(
		_ application: UIApplication,
		didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
	) -> Bool {
		_createPipeline()
		_createDocumentsDirectories()
		ResetView.clearWorkCache()
		_addDefaultCertificates()
		_addSEURepository()
		_configureInstallDefaults()
		_refreshCertificateRevocation()
		return true
	}

	/// iOS 18 and later refuse the fully local install unless the app carries
	/// entitlements a sideloaded build cannot have, so a fresh install (and
	/// anyone upgrading from the broken 4.3.x) starts on Semi Local. It needs
	/// no certificate: the install manifest comes from an HTTPS host and the
	/// package still comes from this device.
	private static let installDefaultsKey = "seusign.didSelectSemiLocalInstall.v1"

	private func _configureInstallDefaults() {
		// Anyone still on Fully Local cannot install on iOS 18 or later, so
		// move them to the method that works there.
		if #available(iOS 18.0, *), UserDefaults.standard.integer(forKey: "SEUsign.serverMethod") == 0 {
			UserDefaults.standard.set(1, forKey: "SEUsign.serverMethod")
		}

		guard UserDefaults.standard.bool(forKey: Self.installDefaultsKey) == false else {
			return
		}

		UserDefaults.standard.set(1, forKey: "SEUsign.serverMethod")
		UserDefaults.standard.set(true, forKey: "SEUsign.ipFix")
		UserDefaults.standard.set(true, forKey: Self.installDefaultsKey)
	}

	/// The SEU community repository, added on first launch so its apps are
	/// ready in Sources without pasting the URL by hand. It is only added
	/// once: deleting it later is respected, and a failed fetch is retried
	/// on the next launch.
	private static let seuRepositoryURL = URL(
		string: "https://raw.githubusercontent.com/DatOneFlareon/The-SEU-app-repo-for-the-gangalang/main/SEU.json"
	)!
	private static let seuRepositoryKey = "seusign.didAddSEURepository.v2"
	private static let legacyRepositoryURL = "https://raw.githubusercontent.com/uxp70/SEUsign/refs/heads/main/app-repo.json"
	private static let legacyRepositoryKey = "seusign.didAddSEURepository"

	private func _addSEURepository() {
		_removeLegacyRepository()

		guard UserDefaults.standard.bool(forKey: Self.seuRepositoryKey) == false else {
			return
		}

		let url = Self.seuRepositoryURL
		let alreadyAdded = Storage.shared.getSources().contains {
			$0.sourceURL?.absoluteString == url.absoluteString
		}

		guard !alreadyAdded else {
			UserDefaults.standard.set(true, forKey: Self.seuRepositoryKey)
			return
		}

		NBFetchService().fetch(from: url) { (result: Result<ASRepository, Error>) in
			switch result {
			case .success(let repository):
				DispatchQueue.main.async {
					Storage.shared.addSource(url, repository: repository) { error in
						if let error {
							Logger.misc.error("Failed to add the SEU repository: \(error.localizedDescription)")
						} else {
							UserDefaults.standard.set(true, forKey: Self.seuRepositoryKey)
							Logger.misc.info("Added the SEU repository")
						}
					}
				}
			case .failure(let error):
				Logger.misc.error("Failed to fetch the SEU repository: \(error.localizedDescription)")
			}
		}
	}
	
	/// 4.3.0 briefly added the app's own repository instead of the SEU one.
	/// Drop that entry once, then let the corrected repository be added.
	private func _removeLegacyRepository() {
		guard UserDefaults.standard.bool(forKey: Self.legacyRepositoryKey) else { return }

		for source in Storage.shared.getSources()
		where source.sourceURL?.absoluteString == Self.legacyRepositoryURL {
			Storage.shared.deleteSource(for: source)
		}

		UserDefaults.standard.removeObject(forKey: Self.legacyRepositoryKey)
	}

	private func _createPipeline() {
		DataLoader.sharedUrlCache.diskCapacity = 0
		
		let pipeline = ImagePipeline {
			let dataLoader: DataLoader = {
				let config = URLSessionConfiguration.default
				config.urlCache = nil
				return DataLoader(configuration: config)
			}()
			let dataCache = try? DataCache(name: "seusign.datacache") // disk cache
			let imageCache = Nuke.ImageCache() // memory cache
			dataCache?.sizeLimit = 500 * 1024 * 1024
			imageCache.costLimit = 100 * 1024 * 1024
			$0.dataCache = dataCache
			$0.imageCache = imageCache
			$0.dataLoader = dataLoader
			$0.dataCachePolicy = .automatic
			$0.isStoringPreviewsInMemoryCache = false
		}
		
		ImagePipeline.shared = pipeline
	}
	
	private func _createDocumentsDirectories() {
		let fileManager = FileManager.default

		let directories: [URL] = [
			fileManager.archives,
			fileManager.certificates,
			fileManager.signed,
			fileManager.unsigned
		]
		
		for url in directories {
			try? fileManager.createDirectoryIfNeeded(at: url)
		}
	}
	
	/// Re-checks every imported certificate against Apple, so a certificate that
	/// was revoked after it was imported is flagged before it is used to sign.
	/// Signing and installing are still allowed: a revoked certificate can still
	/// work on a device that cannot reach Apple's revocation check, so this is a
	/// warning rather than a block.
	private func _refreshCertificateRevocation() {
		for cert in Storage.shared.getAllCertificates() {
			Storage.shared.revokagedCertificate(for: cert)
		}
	}

	private func _addDefaultCertificates() {
		guard
			UserDefaults.standard.bool(forKey: "seusign.didImportDefaultCertificates") == false,
			let signingAssetsURL = Bundle.main.url(forResource: "signing-assets", withExtension: nil)
		else {
			return
		}
		
		do {
			let folderContents = try FileManager.default.contentsOfDirectory(
				at: signingAssetsURL,
				includingPropertiesForKeys: nil,
				options: .skipsHiddenFiles
			)
			
			for folderURL in folderContents {
				guard folderURL.hasDirectoryPath else { continue }
				
				let certName = folderURL.lastPathComponent
				
				let p12Url = folderURL.appendingPathComponent("cert.p12")
				let provisionUrl = folderURL.appendingPathComponent("cert.mobileprovision")
				let passwordUrl = folderURL.appendingPathComponent("cert.txt")
				
				guard
					FileManager.default.fileExists(atPath: p12Url.path),
					FileManager.default.fileExists(atPath: provisionUrl.path),
					FileManager.default.fileExists(atPath: passwordUrl.path)
				else {
					Logger.misc.warning("Skipping \(certName): missing required files")
					continue
				}
				
				let password = try String(contentsOf: passwordUrl, encoding: .utf8)
				
				FR.handleCertificateFiles(
					p12URL: p12Url,
					provisionURL: provisionUrl,
					p12Password: password,
					certificateName: certName,
					isDefault: true
				) { _ in
					
				}
			}
			UserDefaults.standard.set(true, forKey: "seusign.didImportDefaultCertificates")
		} catch {
			Logger.misc.error("Failed to list signing-assets: \(error)")
		}
	}

}
