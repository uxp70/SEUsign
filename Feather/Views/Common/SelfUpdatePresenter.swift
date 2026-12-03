//
//  SelfUpdatePresenter.swift
//  Feather
//
//  Runs the app's own update check at the root of the UI and presents the
//  install screen once the downloaded update has been signed.
//

import SwiftUI

struct SelfUpdatePresenter: ViewModifier {
	@ObservedObject private var _manager = SelfUpdateManager.shared
	@Environment(\.scenePhase) private var _scenePhase

	func body(content: Content) -> some View {
		content
			.overlay {
				if _manager.stage != .idle {
					_progress()
				}
			}
			.animation(.easeInOut(duration: 0.2), value: _manager.stage)
			.sheet(item: $_manager.appToInstall) { app in
				InstallPreviewView(app: app.base, isSelfUpdate: true)
					.presentationDetents([.height(200)])
					.presentationDragIndicator(.visible)
			}
			.task {
				await _manager.checkIfNeeded()
			}
			.onChange(of: _scenePhase) { phase in
				guard phase == .active else { return }
				Task { @MainActor in
					_manager.presentPendingUpdatePrompt()
					await _manager.checkIfNeeded()
				}
			}
	}

	@ViewBuilder
	private func _progress() -> some View {
		ZStack {
			Color.black.opacity(0.2)
				.ignoresSafeArea()
			VStack(spacing: 10) {
				ProgressView()
				Text(verbatim: _manager.stage == .downloading
					? String.localized("Downloading update…")
					: String.localized("Signing update…")
				)
				.font(.footnote)
				.foregroundStyle(.secondary)
				.multilineTextAlignment(.center)
			}
			.padding(20)
			.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		}
	}
}

extension View {
	/// Installs the app's own update check and its install prompt.
	func selfUpdatePrompt() -> some View {
		modifier(SelfUpdatePresenter())
	}
}
