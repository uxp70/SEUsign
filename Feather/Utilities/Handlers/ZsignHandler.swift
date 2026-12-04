//
//  ZsignHandler.swift
//  Feather
//
//  Created by samara on 17.04.2025.
//

import Foundation
import Zsign
import UIKit

final class ZsignHandler {
	var hadError: Error?
	
	private var _appUrl: URL
	private var _options: Options
	private var _certificate: CertificatePair?
	private var _provisionURL: URL?
	
	init(
		appUrl: URL,
		options: Options = OptionsManager.shared.options,
		cert: CertificatePair? = nil,
		provisionURL: URL? = nil
	) {
		self._appUrl = appUrl
		self._options = options
		self._certificate = cert
		self._provisionURL = provisionURL
	}
	
	func disinject() async throws {
		guard !_options.disInjectionFiles.isEmpty else {
			return
		}
		
		let bundle = Bundle(url: _appUrl)
		let execPath = _appUrl.appendingPathComponent(bundle?.exec ?? "").relativePath
		
		if !Zsign.removeDylibs(appExecutable: execPath, using: _options.disInjectionFiles) {
			throw SigningFileHandlerError.disinjectFailed
		}
	}
	
	func sign() async throws {
		guard let cert = _certificate else {
			throw SigningFileHandlerError.missingCertifcate
		}
		
		// A revoked certificate still signs an IPA. iOS may refuse to open the
		// result ("Unable to Verify App"), but it can work on a device that
		// cannot reach Apple's revocation check, so the UI warns and lets the
		// user continue instead of blocking here. An expired provisioning
		// profile, however, can never install.
		if let expiration = cert.expiration, expiration <= Date() {
			throw ZsignCertificateError.expired
		}

		let provision = _provisionURL ?? Storage.shared.getFile(.provision, from: cert)

		let _ = Zsign.sign(
			appPath: _appUrl.relativePath,
			provisionPath: provision?.path ?? "",
			p12Path: Storage.shared.getFile(.certificate, from: cert)?.path ?? "",
			p12Password: cert.password ?? "",
			entitlementsPath: _options.appEntitlementsFile?.path ?? "",
			removeProvision: !_options.removeProvisioning,
			completion: { success in
				if !success {
					self.hadError = SigningFileHandlerError.signFailed
				}
			}
		)
	}
	
	func adhocSign() async throws {
		let _ = Zsign.sign(
			appPath: _appUrl.relativePath,
			entitlementsPath: _options.appEntitlementsFile?.path ?? "",
			adhoc: true,
			removeProvision: !_options.removeProvisioning,
			completion: { success in
				if !success {
					self.hadError = SigningFileHandlerError.signFailed
				}
			}
		)
	}
}

// MARK: - Errors
enum ZsignCertificateError: LocalizedError {
	case expired
	
	var errorDescription: String? {
		switch self {
		case .expired:
			"This certificate has expired, so apps signed with it will not open. Import a working certificate and try again."
		}
	}
}
