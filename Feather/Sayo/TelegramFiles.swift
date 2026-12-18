//
//  TelegramFiles.swift
//  Feather (fork)
//
//  "Files from Telegram": sign in to Telegram inside Feather, find every IPA in the chats and
//  channels the account sees, download one and import it into the Library.
//

import Foundation
import UIKit

struct TGFile: Identifiable, Equatable {
	let chatID: Int64
	let messageID: Int64
	let chatTitle: String
	let isChannel: Bool
	let fileName: String
	let size: Int64
	let date: Date
	let fileID: Int
	let caption: String
	var id: String { "\(chatID)_\(messageID)" }
}

@MainActor
final class TelegramFiles: ObservableObject {
	static let shared = TelegramFiles()

	enum State: Equatable {
		case off
		case starting
		case needsKeys
		case waitPhone
		case waitCode(String)
		case waitPassword(String)
		case waitEmail
		case waitEmailCode(String)
		case unsupported(String)
		case ready
		case loggingOut
	}

	enum Scope: String, CaseIterable, Identifiable {
		case all, channels, groups, chats
		var id: String { rawValue }
		var title: String {
			switch self {
			case .all: return L("All")
			case .channels: return L("Channels")
			case .groups: return L("Groups")
			case .chats: return L("Private Chats")
			}
		}
		var filter: [String: Any]? {
			switch self {
			case .all: return nil
			case .channels: return ["@type": "searchMessagesChatTypeFilterChannel"]
			case .groups: return ["@type": "searchMessagesChatTypeFilterGroup"]
			case .chats: return ["@type": "searchMessagesChatTypeFilterPrivate"]
			}
		}
	}

	@Published private(set) var state: State = .off
	@Published private(set) var files: [TGFile] = []
	@Published private(set) var searching = false
	@Published private(set) var canLoadMore = false
	@Published private(set) var progress: [Int: Double] = [:]  // file id → 0…1 while downloading
	@Published private(set) var importing: Set<Int> = []
	@Published var lastError: String?
	@Published var scope: Scope = .all { didSet { if oldValue != scope { Task { await search() } } } }
	@Published private(set) var me: String = ""

	static let wasSignedInKey = "Sayo.tg.signedIn"
	static let apiIDKey = "Sayo.tg.apiID"
	static let apiHashKey = "Sayo.tg.apiHash"

	private var client: TDClient?
	private var nextOffset = ""
	private var chatTitles: [Int64: (String, Bool)] = [:]
	private var waiting: [Int: TGFile] = [:]   // downloads to import once complete
	private var bgTask: UIBackgroundTaskIdentifier = .invalid
	private var paramsSent = false

	var apiID: Int {
		let custom = UserDefaults.standard.integer(forKey: Self.apiIDKey)
		return custom != 0 ? custom : TelegramKeys.apiID
	}
	var apiHash: String {
		let custom = UserDefaults.standard.string(forKey: Self.apiHashKey) ?? ""
		return custom.isEmpty ? TelegramKeys.apiHash : custom
	}

	static var dataDir: URL {
		URL.applicationSupportDirectory.appendingPathComponent("Telegram", isDirectory: true)
	}
	static var filesDir: URL {
		URL.cachesDirectory.appendingPathComponent("TelegramFiles", isDirectory: true)
	}

	// MARK: Session

	/// Starts TDLib (once). Safe to call every time the screen opens.
	func start() {
		guard client == nil else { return }
		guard apiID != 0, !apiHash.isEmpty else {
			state = .needsKeys
			return
		}
		state = .starting
		let c = TDClient.shared
		c.onUpdate = { obj in
			Task { @MainActor in TelegramFiles.shared.handleUpdate(obj) }
		}
		client = c
		// The first state update may have come before onUpdate was set: ask for it.
		c.send(["@type": "getAuthorizationState"]) { r in
			if case .success(let s) = r {
				Task { @MainActor in TelegramFiles.shared.handleAuth(s) }
			}
		}
	}

	/// After new keys were typed in Settings.
	func retryStart() {
		guard let client else { return start() }
		// TDLib takes the keys only when it starts: close it, the Closed state reopens it.
		state = .starting
		client.send(["@type": "close"])
	}

	private func handleUpdate(_ obj: [String: Any]) {
		switch obj["@type"] as? String {
		case "updateAuthorizationState":
			if let s = obj["authorization_state"] as? [String: Any] { handleAuth(s) }
		case "updateFile":
			if let f = obj["file"] as? [String: Any] { handleFile(f) }
		default:
			break
		}
	}

	private func handleAuth(_ s: [String: Any]) {
		switch s["@type"] as? String {
		case "authorizationStateWaitTdlibParameters":
			if !paramsSent {
				paramsSent = true
				sendParameters()
			}
		case "authorizationStateWaitPhoneNumber":
			state = .waitPhone
		case "authorizationStateWaitCode":
			state = .waitCode(Self.codeHint(s["code_info"] as? [String: Any]))
		case "authorizationStateWaitPassword":
			state = .waitPassword(s["password_hint"] as? String ?? "")
		case "authorizationStateWaitEmailAddress":
			state = .waitEmail
		case "authorizationStateWaitEmailCode":
			let info = s["code_info"] as? [String: Any]
			state = .waitEmailCode(info?["email_address_pattern"] as? String ?? "")
		case "authorizationStateWaitRegistration":
			state = .unsupported(L("This phone number has no Telegram account. Sign up in the Telegram app first."))
		case "authorizationStateWaitOtherDeviceConfirmation", "authorizationStateWaitPremiumPurchase":
			state = .unsupported(L("Telegram asks for a sign-in method Feather does not support. Try again later."))
		case "authorizationStateReady":
			state = .ready
			UserDefaults.standard.set(true, forKey: Self.wasSignedInKey)
			Task {
				await loadMe()
				if files.isEmpty { await search() }
			}
		case "authorizationStateLoggingOut":
			state = .loggingOut
		case "authorizationStateClosed":
			// TDLib closes the client after logOut; the next start makes a fresh one.
			UserDefaults.standard.set(false, forKey: Self.wasSignedInKey)
			files = []
			me = ""
			state = .starting
			paramsSent = false
			client?.reopen()
		default:
			break
		}
	}

	private func sendParameters() {
		let fm = FileManager.default
		try? fm.createDirectory(at: Self.dataDir, withIntermediateDirectories: true)
		try? fm.createDirectory(at: Self.filesDir, withIntermediateDirectories: true)
		var dataDir = Self.dataDir
		var rv = URLResourceValues()
		rv.isExcludedFromBackup = true
		try? dataDir.setResourceValues(rv)
		let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
		let params: [String: Any] = [
			"@type": "setTdlibParameters",
			"use_test_dc": false,
			"database_directory": Self.dataDir.path,
			"files_directory": Self.filesDir.path,
			"database_encryption_key": "",
			"use_file_database": true,
			"use_chat_info_database": true,
			"use_message_database": false,
			"use_secret_chats": false,
			"api_id": apiID,
			"api_hash": apiHash,
			"system_language_code": Locale.current.language.languageCode?.identifier ?? "en",
			"device_model": UIDevice.current.model,
			"system_version": UIDevice.current.systemVersion,
			"application_version": "Feather \(version)"
		]
		client?.send(params) { [weak self] r in
			if case .failure(let e) = r {
				Task { @MainActor in
					self?.lastError = Self.readable(e)
					if e.localizedDescription.uppercased().contains("API_ID") { self?.state = .needsKeys }
				}
			}
		}
	}

	private static func codeHint(_ info: [String: Any]?) -> String {
		let type = (info?["type"] as? [String: Any])?["@type"] as? String ?? ""
		switch type {
		case "authenticationCodeTypeTelegramMessage": return L("The code was sent to your Telegram app.")
		case "authenticationCodeTypeSms", "authenticationCodeTypeSmsWord", "authenticationCodeTypeSmsPhrase":
			return L("The code was sent by SMS.")
		case "authenticationCodeTypeCall", "authenticationCodeTypeFlashCall", "authenticationCodeTypeMissedCall":
			return L("You will get a call with the code.")
		case "authenticationCodeTypeFragment": return L("The code was sent to Fragment.")
		default: return L("Enter the code Telegram sent you.")
		}
	}

	// MARK: Sign-in steps

	func sendPhone(_ phone: String) async {
		let digits = phone.filter { $0.isNumber || $0 == "+" }
		await run(["@type": "setAuthenticationPhoneNumber", "phone_number": digits])
	}

	func sendCode(_ code: String) async {
		await run(["@type": "checkAuthenticationCode", "code": code.filter(\.isNumber)])
	}

	func sendPassword(_ password: String) async {
		await run(["@type": "checkAuthenticationPassword", "password": password])
	}

	func sendEmail(_ email: String) async {
		await run(["@type": "setAuthenticationEmailAddress", "email_address": email.trimmingCharacters(in: .whitespaces)])
	}

	func sendEmailCode(_ code: String) async {
		await run(["@type": "checkAuthenticationEmailCode",
				   "code": ["@type": "emailAddressAuthenticationCode", "code": code.filter(\.isNumber)]])
	}

	func logOut() async {
		await run(["@type": "logOut"])
	}

	private func run(_ q: [String: Any]) async {
		guard let client else { return }
		lastError = nil
		do {
			_ = try await client.request(q)
		} catch {
			lastError = Self.readable(error)
			if error.localizedDescription.uppercased().contains("API_ID") { state = .needsKeys }
		}
	}

	private static func readable(_ e: Error) -> String {
		let m = e.localizedDescription
		switch m {
		case "PHONE_NUMBER_INVALID": return L("Invalid phone number.")
		case "PHONE_CODE_INVALID": return L("Wrong code.")
		case "PHONE_CODE_EXPIRED": return L("The code has expired, request a new one.")
		case "PASSWORD_HASH_INVALID": return L("Wrong password.")
		case "API_ID_INVALID", "API_ID_PUBLISHED_FLOOD": return L("Telegram rejected the API key. Enter your own below.")
		default:
			if m.hasPrefix("FLOOD_WAIT") || m.hasPrefix("Too Many Requests") {
				return L("Too many attempts. Telegram asks to wait: ") + m
			}
			return m
		}
	}

	private func loadMe() async {
		guard let client, let u = try? await client.request(["@type": "getMe"]) else { return }
		let name = [u["first_name"] as? String, u["last_name"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
		let phone = u["phone_number"] as? String ?? ""
		me = name.isEmpty ? "+" + phone : name
	}

	// MARK: Search

	/// Every document named *.ipa / *.tipa in the account's chats, newest first.
	func search() async {
		guard state == .ready, let client, !searching else { return }
		searching = true
		lastError = nil
		nextOffset = ""
		var found: [TGFile] = []
		// Telegram's search is by words; "ipa" matches the extension of the file name.
		for _ in 0..<5 {
			let page = await fetchPage(client)
			found += page
			if nextOffset.isEmpty { break }
		}
		files = Self.dedup(found)
		canLoadMore = !nextOffset.isEmpty
		searching = false
	}

	func loadMore() async {
		guard state == .ready, let client, !searching, !nextOffset.isEmpty else { return }
		searching = true
		var found: [TGFile] = []
		for _ in 0..<5 {
			found += await fetchPage(client)
			if nextOffset.isEmpty { break }
		}
		files = Self.dedup(files + found)
		canLoadMore = !nextOffset.isEmpty
		searching = false
	}

	private static func dedup(_ list: [TGFile]) -> [TGFile] {
		var seen = Set<String>()
		return list.filter { seen.insert($0.id).inserted }.sorted { $0.date > $1.date }
	}

	private func fetchPage(_ client: TDClient) async -> [TGFile] {
		var q: [String: Any] = [
			"@type": "searchMessages",
			"query": "ipa",
			"offset": nextOffset,
			"limit": 100,
			"filter": ["@type": "searchMessagesFilterDocument"],
			"min_date": 0,
			"max_date": 0
		]
		if let f = scope.filter { q["chat_type_filter"] = f }
		do {
			let r = try await client.request(q)
			nextOffset = r["next_offset"] as? String ?? ""
			var out: [TGFile] = []
			for m in r["messages"] as? [[String: Any]] ?? [] {
				if let f = await file(from: m, client: client) { out.append(f) }
			}
			return out
		} catch {
			nextOffset = ""
			lastError = Self.readable(error)
			return []
		}
	}

	private func file(from m: [String: Any], client: TDClient) async -> TGFile? {
		guard
			let content = m["content"] as? [String: Any],
			content["@type"] as? String == "messageDocument",
			let doc = content["document"] as? [String: Any],
			let name = doc["file_name"] as? String,
			["ipa", "tipa"].contains((name as NSString).pathExtension.lowercased()),
			let file = doc["document"] as? [String: Any],
			let fileID = file["id"] as? Int
		else { return nil }
		let chatID = Self.int64(m["chat_id"])
		let (title, isChannel) = await chatInfo(chatID, client: client)
		let size = max(Self.int64(file["size"]), Self.int64(file["expected_size"]))
		let caption = ((content["caption"] as? [String: Any])?["text"] as? String) ?? ""
		updateProgress(file)
		return TGFile(
			chatID: chatID,
			messageID: Self.int64(m["id"]),
			chatTitle: title,
			isChannel: isChannel,
			fileName: name,
			size: size,
			date: Date(timeIntervalSince1970: TimeInterval(Self.int64(m["date"]))),
			fileID: fileID,
			caption: caption
		)
	}

	private func chatInfo(_ id: Int64, client: TDClient) async -> (String, Bool) {
		if let c = chatTitles[id] { return c }
		guard let chat = try? await client.request(["@type": "getChat", "chat_id": id]) else { return ("", false) }
		let type = chat["type"] as? [String: Any]
		let isChannel = type?["@type"] as? String == "chatTypeSupergroup" && (type?["is_channel"] as? Bool ?? false)
		let info = (chat["title"] as? String ?? "", isChannel)
		chatTitles[id] = info
		return info
	}

	static func int64(_ v: Any?) -> Int64 {
		if let n = v as? NSNumber { return n.int64Value }
		if let s = v as? String { return Int64(s) ?? 0 }
		return 0
	}

	// MARK: Download → Library

	func download(_ f: TGFile) {
		guard let client, progress[f.fileID] == nil, !importing.contains(f.fileID) else { return }
		waiting[f.fileID] = f
		progress[f.fileID] = 0
		IncomingLog.add("Telegram: качаю «\(f.fileName)» из «\(f.chatTitle)»")
		beginBackground()
		client.send(["@type": "downloadFile", "file_id": f.fileID, "priority": 32,
					 "offset": 0, "limit": 0, "synchronous": false]) { [weak self] r in
			Task { @MainActor in
				switch r {
				case .success(let file): self?.handleFile(file)
				case .failure(let e):
					self?.progress[f.fileID] = nil
					self?.waiting[f.fileID] = nil
					self?.lastError = Self.readable(e)
					IncomingLog.add("Telegram: не скачалось «\(f.fileName)»: \(e.localizedDescription)")
					self?.endBackgroundIfIdle()
				}
			}
		}
	}

	func cancel(_ f: TGFile) {
		client?.send(["@type": "cancelDownloadFile", "file_id": f.fileID, "only_if_pending": false])
		client?.send(["@type": "deleteFile", "file_id": f.fileID])
		progress[f.fileID] = nil
		waiting[f.fileID] = nil
		endBackgroundIfIdle()
	}

	private func updateProgress(_ file: [String: Any]) {
		guard let id = file["id"] as? Int, let local = file["local"] as? [String: Any] else { return }
		let size = max(Self.int64(file["size"]), Self.int64(file["expected_size"]))
		let done = Self.int64(local["downloaded_size"])
		if local["is_downloading_active"] as? Bool == true, size > 0 {
			progress[id] = min(1, Double(done) / Double(size))
		}
	}

	private func handleFile(_ file: [String: Any]) {
		guard let id = file["id"] as? Int, let local = file["local"] as? [String: Any] else { return }
		updateProgress(file)
		guard
			local["is_downloading_completed"] as? Bool == true,
			let path = local["path"] as? String, !path.isEmpty,
			let f = waiting.removeValue(forKey: id)
		else {
			if local["is_downloading_active"] as? Bool == false,
			   local["is_downloading_completed"] as? Bool == false,
			   waiting[id] != nil, progress[id] != nil, (progress[id] ?? 0) > 0 {
				// Stopped without finishing (network lost): let the user tap again.
				progress[id] = nil
				waiting[id] = nil
				endBackgroundIfIdle()
			}
			return
		}
		progress[id] = nil
		importing.insert(id)
		IncomingLog.add("Telegram: скачан «\(f.fileName)», импортирую")
		var src = URL(fileURLWithPath: path)
		// TDLib may store the file under another name; Feather needs the .ipa extension.
		let ext = src.pathExtension.lowercased()
		if ext != "ipa" && ext != "tipa" {
			let dst = src.deletingLastPathComponent().appendingPathComponent(f.fileName)
			try? FileManager.default.removeItem(at: dst)
			if (try? FileManager.default.moveItem(at: src, to: dst)) != nil { src = dst }
		}
		IncomingFiles.importIPA(src) { [weak self] ok in
			Task { @MainActor in
				guard let self else { return }
				self.importing.remove(id)
				// The Library has its own copy now; free the space TDLib used.
				try? FileManager.default.removeItem(at: src)
				self.client?.send(["@type": "deleteFile", "file_id": id])
				if ok { UINotificationFeedbackGenerator().notificationOccurred(.success) }
				self.endBackgroundIfIdle()
			}
		}
	}

	private func beginBackground() {
		guard bgTask == .invalid else { return }
		bgTask = UIApplication.shared.beginBackgroundTask(withName: "feather.telegram.download") { [weak self] in
			Task { @MainActor in self?.endBackground() }
		}
	}

	private func endBackgroundIfIdle() {
		if progress.isEmpty && importing.isEmpty { endBackground() }
	}

	private func endBackground() {
		guard bgTask != .invalid else { return }
		UIApplication.shared.endBackgroundTask(bgTask)
		bgTask = .invalid
	}
}
