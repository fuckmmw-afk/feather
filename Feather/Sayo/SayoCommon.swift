//
//  SayoCommon.swift
//  Feather (fork)
//
//  Settings and helpers shared by the features ported from the SayoSign fork:
//  tweaks from sources, background refresh, signing on a server, incoming files log.
//

import Foundation
import UIKit
import UserNotifications

/// Localized string (keys are English, translations live in Localizable.xcstrings).
func L(_ s: String) -> String { String.localized(s) }
func LF(_ s: String, _ args: CVarArg...) -> String { String(format: String.localized(s), arguments: args) }

struct SayoError: LocalizedError {
	let message: String
	init(_ m: String) { message = m }
	var errorDescription: String? { message }
}

enum SayoSettings {
	static let autoUpdateTweaksKey = "Sayo.autoUpdateTweaks"
	static let autoAttachTweaksKey = "Sayo.autoAttachTweaks"
	static let backgroundRefreshKey = "Sayo.backgroundRefresh"
	static let remoteSigningKey = "Sayo.remoteSigning"
	static let remoteServerKey = "Sayo.remoteServer"
	static let remoteKeepCopyKey = "Sayo.remoteKeepCopy"
	static let defaultRemoteServer = "https://fuckmmw.space/sign"

	private static func bool(_ key: String, _ def: Bool) -> Bool {
		UserDefaults.standard.object(forKey: key) == nil ? def : UserDefaults.standard.bool(forKey: key)
	}

	/// Download new versions of source tweaks whenever sources refresh.
	static var autoUpdateTweaks: Bool { bool(autoUpdateTweaksKey, true) }
	/// Pre-select a source tweak when signing an app it targets, and fetch it with that app.
	static var autoAttachTweaks: Bool { bool(autoAttachTweaksKey, true) }
	/// Let iOS wake the app about hourly to check sources for tweak updates.
	static var backgroundRefresh: Bool { bool(backgroundRefreshKey, true) }
	/// Sign on the signing server instead of this iPhone by default.
	static var remoteSigning: Bool { bool(remoteSigningKey, false) }
	/// Keep a copy of every server-signed app in the Signed library.
	static var remoteKeepCopy: Bool { bool(remoteKeepCopyKey, true) }
	static var remoteServer: String {
		UserDefaults.standard.string(forKey: remoteServerKey) ?? defaultRemoteServer
	}

	static func askForNotifications() {
		UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
	}

	/// A notification when the app is in the background, nothing otherwise (the UI shows it).
	static func notify(title: String, body: String) {
		let content = UNMutableNotificationContent()
		content.title = title
		content.body = body
		content.sound = .default
		UNUserNotificationCenter.current().add(
			UNNotificationRequest(identifier: "sayo." + UUID().uuidString, content: content, trigger: nil)
		)
	}
}

/// Shows notifications while the app is open too (tweak updates, server signing done).
final class SayoNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
	static let shared = SayoNotificationDelegate()
	func userNotificationCenter(
		_ center: UNUserNotificationCenter,
		willPresent notification: UNNotification,
		withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
	) {
		completionHandler([.banner, .list, .sound])
	}
}

/// Log of files handed to the app ("Share" / "Open in"), shown in Settings, never written to a file.
enum IncomingLog {
	static let key = "Sayo.incomingLog"

	static var text: String { UserDefaults.standard.string(forKey: key) ?? "" }

	static func add(_ line: String) {
		let f = DateFormatter()
		f.dateFormat = "dd.MM HH:mm:ss"
		var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
		lines.append("\(f.string(from: Date()))  \(line)")
		if lines.count > 200 { lines.removeFirst(lines.count - 200) }
		UserDefaults.standard.set(lines.joined(separator: "\n"), forKey: key)
	}

	static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

extension FileManager {
	/// Documents/Tweaks: tweaks downloaded from sources.
	var sourceTweaks: URL {
		URL.documentsDirectory.appendingPathComponent("Tweaks")
	}

	func sayoFileSize(_ u: URL) -> Int64 {
		(try? attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.int64Value ?? 0
	}
}

enum FileKind {
	/// "dylib", "deb" or "zip" judged by the file's first bytes (a server's error page is none).
	static func sniff(_ file: URL) -> String? {
		guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
		defer { try? h.close() }
		guard let head = try? h.read(upToCount: 8), head.count >= 4 else { return nil }
		let b = [UInt8](head)
		if b[0] == 0x50, b[1] == 0x4B, b[2] == 0x03 || b[2] == 0x05, b[3] == 0x04 || b[3] == 0x06 { return "zip" }
		if b.count >= 7, String(bytes: b[0..<7], encoding: .ascii) == "!<arch>" { return "deb" }
		let magic = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
		let machO: Set<UInt32> = [0xcffaedfe, 0xcefaedfe, 0xfeedfacf, 0xfeedface, 0xcafebabe, 0xbebafeca]
		return machO.contains(magic) ? "dylib" : nil
	}
}
