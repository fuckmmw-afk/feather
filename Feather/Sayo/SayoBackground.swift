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

	/// Paths being imported now, so the Inbox scan does not start the same file twice.
	private static var inFlight = Set<String>()

	/// An IPA whatever its name, imported with the same progress bar as "Import from Files"
	/// (Feather itself imported shared files silently and dropped every error).
	static func importIPA(_ url: URL, onFinish: ((Bool) -> Void)? = nil) {
		let key = url.resolvingSymlinksInPath().path
		guard !inFlight.contains(key) else {
			IncomingLog.add("уже импортируется: \(url.lastPathComponent)")
			onFinish?(false)
			return
		}
		inFlight.insert(key)
		let fm = FileManager.default
		let scoped = url.startAccessingSecurityScopedResource()
		var src = url
		let ext = url.pathExtension.lowercased()
		if ext != "ipa" && ext != "tipa" {
			// Zip needs the extension; a hard link (or clone) costs nothing even for gigabytes.
			let dir = fm.temporaryDirectory.appendingPathComponent("SayoIncoming_" + UUID().uuidString, isDirectory: true)
			try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
			let dst = dir.appendingPathComponent((url.lastPathComponent.isEmpty ? "app" : url.lastPathComponent) + ".ipa")
			do {
				do { try fm.linkItem(at: url, to: dst) } catch { try fm.copyItem(at: url, to: dst) }
				src = dst
			} catch {
				IncomingLog.add("не удалось скопировать: \(error.localizedDescription)")
				if scoped { url.stopAccessingSecurityScopedResource() }
				inFlight.remove(key)
				UIAlertController.showAlertWithOk(title: .localized("Error"), message: error.localizedDescription)
				onFinish?(false)
				return
			}
		}
		let size = fm.sayoFileSize(src)
		IncomingLog.add("импорт \(url.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))")
		let dm = DownloadManager.shared
		let dl = dm.startArchive(from: src, id: "FeatherManualDownload_\(UUID().uuidString)")
		let started = Date()
		FR.handlePackageFile(src, download: dl) { err in
			if let i = dm.getDownloadIndex(by: dl.id) { dm.cancelDownload(dm.downloads[i]) }
			if scoped { url.stopAccessingSecurityScopedResource() }
			inFlight.remove(key)
			if src != url { try? fm.removeItem(at: src.deletingLastPathComponent()) }
			let secs = Int(Date().timeIntervalSince(started))
			if let err {
				IncomingLog.add("импорт не удался (\(secs) с): \(err.localizedDescription)")
				let free = (try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
					.volumeAvailableCapacityForImportantUsage ?? 0
				UIAlertController.showAlertWithOk(
					title: .localized("Error"),
					message: LF("Could not import %@: %@\n\nFree space: %@", url.lastPathComponent, err.localizedDescription,
								ByteCountFormatter.string(fromByteCount: free, countStyle: .file))
				)
			} else {
				IncomingLog.add("импортирован в библиотеку за \(secs) с: \(url.lastPathComponent)")
				UINotificationFeedbackGenerator().notificationOccurred(.success)
				// Files iOS put in Documents/Inbox for us are ours to delete once imported.
				if url.path.contains("/Documents/Inbox/") || url.path.contains("-Inbox/") { try? fm.removeItem(at: url) }
			}
			onFinish?(err == nil)
		}
	}

	/// IPAs left in Documents/Inbox (the open call never came, e.g. on a cold start).
	static func scanInbox() {
		let fm = FileManager.default
		var dirs = [URL.documentsDirectory.appendingPathComponent("Inbox")]
		// Newer iOS hands files over in tmp/<bundle id>-Inbox.
		for d in (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
		where d.lastPathComponent.hasSuffix("-Inbox") {
			dirs.append(d)
		}
		var files: [URL] = []
		for d in dirs {
			files += (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
		}
		let free = (try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
			.volumeAvailableCapacityForImportantUsage ?? 0
		let freeText = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
		if files.isEmpty {
			IncomingLog.add("открыто: входящих файлов нет, свободно \(freeText)")
			return
		}
		IncomingLog.add("открыто: входящих \(files.count) (\(files.map { $0.lastPathComponent }.joined(separator: ", "))), свободно \(freeText)")
		for f in files {
			let kind = FileKind.sniff(f)
			guard kind == "zip" || kind == "dylib" || kind == "deb" else {
				IncomingLog.add("пропущен \(f.lastPathComponent): тип \(kind ?? "?")")
				continue
			}
			// iOS may still be writing a big file: import once its size stops changing.
			let size1 = fm.sayoFileSize(f)
			DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
				let size2 = fm.sayoFileSize(f)
				guard size2 > 0, size1 == size2 else {
					IncomingLog.add("\(f.lastPathComponent) ещё пишется (\(size1) → \(size2)), проверю при следующем открытии")
					return
				}
				if kind == "zip" {
					importIPA(f)
				} else if handle(f) {
					try? fm.removeItem(at: f)
				}
			}
		}
	}
}
