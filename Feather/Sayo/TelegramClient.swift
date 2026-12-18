//
//  TelegramClient.swift
//  Feather (fork)
//
//  A small TDLib JSON client: one Telegram session inside Feather, used to find IPA files
//  in the user's chats and channels and download them ("Files from Telegram").
//

import Foundation
import TDLibFramework

struct TDError: LocalizedError {
	let code: Int
	let message: String
	var errorDescription: String? { message.isEmpty ? "TDLib \(code)" : message }
}

final class TDClient {
	static let shared = TDClient()

	/// Everything TDLib sends that is not an answer to a request (auth state, file progress…).
	var onUpdate: (([String: Any]) -> Void)?

	private var clientID: Int32
	private let lock = NSLock()
	private var handlers: [String: (Result<[String: Any], Error>) -> Void] = [:]
	private var counter = 0

	private init() {
		_ = TDClient.execute(["@type": "setLogVerbosityLevel", "new_verbosity_level": 1])
		clientID = td_create_client_id()
		let thread = Thread { [weak self] in self?.receiveLoop() }
		thread.name = "feather.tdlib"
		thread.qualityOfService = .userInitiated
		thread.start()
		// Any request wakes the client up; it then reports authorizationStateWaitTdlibParameters.
		send(["@type": "getOption", "name": "version"])
	}

	/// TDLib closes a client after logOut; sign-in starts again on a new one.
	func reopen() {
		lock.lock()
		clientID = td_create_client_id()
		lock.unlock()
		send(["@type": "getOption", "name": "version"])
	}

	@discardableResult
	static func execute(_ query: [String: Any]) -> [String: Any]? {
		guard let s = json(query), let r = td_execute(s) else { return nil }
		return parse(String(cString: r))
	}

	func send(_ query: [String: Any], completion: ((Result<[String: Any], Error>) -> Void)? = nil) {
		var q = query
		if let completion {
			lock.lock()
			counter += 1
			let extra = "q\(counter)"
			handlers[extra] = completion
			lock.unlock()
			q["@extra"] = extra
		}
		guard let s = TDClient.json(q) else {
			completion?(.failure(TDError(code: 0, message: "bad request")))
			return
		}
		lock.lock()
		let id = clientID
		lock.unlock()
		td_send(id, s)
	}

	func request(_ query: [String: Any]) async throws -> [String: Any] {
		try await withCheckedThrowingContinuation { cont in
			send(query) { cont.resume(with: $0) }
		}
	}

	private func receiveLoop() {
		while true {
			guard let raw = td_receive(10) else { continue }
			guard let obj = TDClient.parse(String(cString: raw)) else { continue }
			// Updates from a client closed by logOut are of no interest.
			if let cid = obj["@client_id"] as? Int, cid != Int(currentID) { continue }
			if let extra = obj["@extra"] as? String {
				lock.lock()
				let h = handlers.removeValue(forKey: extra)
				lock.unlock()
				if let h {
					if obj["@type"] as? String == "error" {
						h(.failure(TDError(code: obj["code"] as? Int ?? 0, message: obj["message"] as? String ?? "")))
					} else {
						h(.success(obj))
					}
					continue
				}
			}
			onUpdate?(obj)
		}
	}

	private var currentID: Int32 {
		lock.lock()
		defer { lock.unlock() }
		return clientID
	}

	private static func json(_ obj: [String: Any]) -> String? {
		guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
		return String(data: d, encoding: .utf8)
	}

	private static func parse(_ s: String) -> [String: Any]? {
		guard let d = s.data(using: .utf8) else { return nil }
		return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
	}
}
