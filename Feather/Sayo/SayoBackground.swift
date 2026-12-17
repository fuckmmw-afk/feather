//
//  SayoBackground.swift
//  Feather (fork)
//
//  Background App Refresh: about hourly iOS wakes the app to read sources and fetch tweak
//  updates (posting a notification about them). Plus files handed to the app: an IPA is
//  recognised by its contents (the share sheet may pass "gtok 2.6.1" with no extension),
//  and leftovers in Documents/Inbox are imported on the next launch.
//

import BackgroundTasks
import UIKit
import UserNotifications

enum SayoBackgroundRefresh {
	/// Fixed (not derived from the bundle ID), so it still matches Info.plist after re-signing
	/// with another bundle ID.
	static let identifier = "feather.sayo.tweaks-refresh"
	private static var registered = false

	/// From application(_:didFinishLaunchingWithOptions:), before launch ends.
	static func register() {
		#if !targetEnvironment(macCatalyst)
		guard !registered else { return }
		let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
		guard permitted.contains(identifier) else { return }
		registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
			guard let task = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
			handle(task)
		}
		#endif
	}

	/// Asks iOS for a run in about an hour (it picks the moment; Background App Refresh must be on).
	static func schedule() {
		#if !targetEnvironment(macCatalyst)
		guard registered else { return }
		guard SayoSettings.autoUpdateTweaks, SayoSettings.backgroundRefresh else {
			BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
			return
		}
		let r = BGAppRefreshTaskRequest(identifier: identifier)
		r.earliestBeginDate = Date(timeIntervalSinceNow: 3600)
		try? BGTaskScheduler.shared.submit(r)
		#endif
	}

	#if !targetEnvironment(macCatalyst)
	private static func handle(_ task: BGAppRefreshTask) {
		let done = Once()
		let work = Task { @MainActor in
			schedule()
			if !TweakStore.shared.installed.isEmpty {
				await TweakStore.shared.refresh()
			}
			if done.first() { task.setTaskCompleted(success: true) }
		}
		task.expirationHandler = {
			work.cancel()
			if done.first() { task.setTaskCompleted(success: false) }
		}
	}
	#endif

	private final class Once: @unchecked Sendable {
		private let lock = NSLock()
		private var fired = false
		func first() -> Bool {
			lock.lock()
			defer { lock.unlock() }
			if fired { return false }
			fired = true
			return true
		}
	}

	/// Once per launch: notification delegate, background registration.
	static func setUp() {
		UNUserNotificationCenter.current().delegate = SayoNotificationDelegate.shared
		register()
	}
}

enum IncomingFiles {
	/// Files the app was asked to open that are not feather:// links. Returns true if handled.
	static func handle(_ url: URL) -> Bool {
		guard url.isFileURL else { return false }
		let scoped = url.startAccessingSecurityScopedResource()
		defer { if scoped { url.stopAccessingSecurityScopedResource() } }
		let size = FileManager.default.sayoFileSize(url)
		let kind = FileKind.sniff(url)
		IncomingLog.add("получен «\(url.lastPathComponent)», \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), тип: \(kind ?? "?")")
		switch kind {
		case "zip":
			importIPA(url)
			return true
		case "dylib", "deb":
			// A tweak shared to the app goes to Documents/Tweaks, ready to pick when signing.
			let fm = FileManager.default
			try? fm.createDirectory(at: fm.sourceTweaks, withIntermediateDirectories: true)
			var name = url.lastPathComponent
			if (name as NSString).pathExtension.lowercased() != kind { name += "." + (kind ?? "dylib") }
			let dst = fm.sourceTweaks.appendingPathComponent(name)
			try? fm.removeItem(at: dst)
			do {
				try fm.copyItem(at: url, to: dst)
				IncomingLog.add("твик сохранён в Tweaks: \(name)")
				UIAlertController.showAlertWithOk(title: L("Tweaks"), message: LF("%@ saved to Documents/Tweaks. Add it in the signing window → Tweaks.", name))
			} catch {
				IncomingLog.add("не удалось сохранить твик: \(error.localizedDescription)")
			}
			return true
		default:
			return false
		}
	}

	/// An IPA whatever its name: copied with an .ipa extension, then imported as usual.
	static func importIPA(_ url: URL) {
		let fm = FileManager.default
		var src = url
		let ext = url.pathExtension.lowercased()
		if ext != "ipa" && ext != "tipa" {
			let dir = fm.temporaryDirectory.appendingPathComponent("SayoIncoming_" + UUID().uuidString, isDirectory: true)
			try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
			let name = url.lastPathComponent.isEmpty ? "app" : url.lastPathComponent
			let dst = dir.appendingPathComponent(name + ".ipa")
			do {
				try fm.copyItem(at: url, to: dst)
				src = dst
			} catch {
				IncomingLog.add("не удалось скопировать: \(error.localizedDescription)")
				return
			}
		}
		FR.handlePackageFile(src) { err in
			if let err {
				IncomingLog.add("импорт не удался: \(err.localizedDescription)")
			} else {
				IncomingLog.add("импортирован в библиотеку: \(url.lastPathComponent)")
			}
			if src != url { try? fm.removeItem(at: src.deletingLastPathComponent()) }
			// Files iOS put in Documents/Inbox for us are ours to delete once imported.
			if url.path.contains("/Documents/Inbox/") { try? fm.removeItem(at: url) }
		}
	}

	/// IPAs left in Documents/Inbox (the open call never came, e.g. on a cold start).
	static func scanInbox() {
		let inbox = URL.documentsDirectory.appendingPathComponent("Inbox")
		let fm = FileManager.default
		guard let files = try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) else { return }
		for f in files where FileKind.sniff(f) == "zip" {
			// Young files may be the very ones onOpenURL is handling now.
			let age = (try? f.resourceValues(forKeys: [.creationDateKey]).creationDate).map { Date().timeIntervalSince($0) } ?? 999
			guard age > 20 else { continue }
			IncomingLog.add("найден в Inbox: \(f.lastPathComponent)")
			importIPA(f)
		}
	}
}
