//
//  RemoteSigner.swift
//  Feather (fork)
//
//  Signing on your own SayoSign server (sayosign_server.py, same API as the SayoSign fork).
//  The server gets the certificate, profile and options for one job; it fetches the IPA from
//  its source URL itself when it can, otherwise this iPhone uploads it in parts. Tweaks and the
//  hooking framework are uploaded once and found again by checksum. The signed app installs
//  straight from the server; a copy comes back into Signed in the background.
//
//  When the signing options need something only Feather does (appearance, ProMotion, removing
//  single PlugIns, merged entitlements...), the app is modified here first, exactly as for local
//  signing, and the server only signs it.
//

import CryptoKit
import Foundation
import Security
import UIKit
import Zip

enum RemoteSigner {
	struct Info {
		var version: String
		var queue: Int
		var freeDisk: Int64
		var ttl: Int
	}

	// MARK: Key (Keychain)

	private static let keyService = "feather.sayo.remote"
	private static let keyAccount = "remote-signing-key"

	static var key: String {
		get {
			let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keyService,
									kSecAttrAccount as String: keyAccount, kSecReturnData as String: true]
			var out: CFTypeRef?
			guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return "" }
			return String(data: d, encoding: .utf8) ?? ""
		}
		set {
			let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keyService,
									   kSecAttrAccount as String: keyAccount]
			SecItemDelete(base as CFDictionary)
			let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !v.isEmpty else { return }
			var add = base
			add[kSecValueData as String] = Data(v.utf8)
			add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
			SecItemAdd(add as CFDictionary, nil)
		}
	}

	static var isConfigured: Bool {
		!SayoSettings.remoteServer.trimmingCharacters(in: .whitespaces).isEmpty && !key.isEmpty
	}

	/// feather://server?url=https://host/sign&key=<token>
	static func handleLink(_ url: URL) -> Bool {
		guard url.host == "server", let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
		let q = Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
		if let u = q["url"], !u.isEmpty { UserDefaults.standard.set(u, forKey: SayoSettings.remoteServerKey) }
		if let k = q["key"], !k.isEmpty { key = k }
		UserDefaults.standard.set(true, forKey: SayoSettings.remoteSigningKey)
		UIAlertController.showAlertWithOk(title: L("Signing Server"), message: L("The signing server is set up. Signing goes there by default now."))
		return true
	}

	// MARK: HTTP

	static func base() throws -> String {
		var b = SayoSettings.remoteServer.trimmingCharacters(in: .whitespacesAndNewlines)
		if b.isEmpty { throw SayoError(L("Set up the signing server in Settings")) }
		if !b.lowercased().hasPrefix("http") { b = "https://" + b }
		while b.hasSuffix("/") { b.removeLast() }
		return b + "/api"
	}

	struct Response {
		var status: Int
		var json: [String: Any]
		var http: HTTPURLResponse
	}

	/// One session for all requests (connections are reused between parts); upload progress per task.
	final class Transport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
		private var handlers: [Int: (Int64) -> Void] = [:]
		private let lock = NSLock()
		lazy var session: URLSession = {
			let c = URLSessionConfiguration.default
			// Idle timeout per request: a part that stalls this long is retried from where the
			// server says it stopped. The whole transfer has no short limit.
			c.timeoutIntervalForRequest = 120
			c.timeoutIntervalForResource = 6 * 3600
			c.requestCachePolicy = .reloadIgnoringLocalCacheData
			c.urlCache = nil
			c.httpMaximumConnectionsPerHost = 4
			return URLSession(configuration: c, delegate: self, delegateQueue: nil)
		}()
		func set(_ id: Int, _ h: ((Int64) -> Void)?) {
			lock.lock(); handlers[id] = h; lock.unlock()
		}
		func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
						totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
			lock.lock(); let h = handlers[task.taskIdentifier]; lock.unlock()
			h?(totalBytesSent)
		}
	}
	static let transport = Transport()

	/// Errors worth another try: the network, timeouts, Cloudflare/nginx hiccups.
	static func isTransient(_ e: Error) -> Bool {
		guard let u = e as? URLError else { return false }
		switch u.code {
		case .cancelled, .userAuthenticationRequired, .badURL, .unsupportedURL: return false
		default: return true
		}
	}

	/// Exponential backoff with jitter: about 1, 2, 4, 8, 16 s, then 20 s.
	static func backoff(_ attempt: Int) async throws {
		let base = min(20.0, pow(2.0, Double(max(0, attempt - 1))))
		let s = base * Double.random(in: 0.75...1.25)
		try await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
	}

	static func request(_ method: String, _ path: String, json: Any? = nil, body: Data? = nil,
						timeout: TimeInterval? = nil, sent: ((Int64) -> Void)? = nil) async throws -> Response {
		let root = try base()
		guard let url = URL(string: root + path) else { throw SayoError(L("Invalid URL")) }
		var r = URLRequest(url: url)
		r.httpMethod = method
		r.timeoutInterval = timeout ?? (body != nil ? 120 : 30)
		r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
		r.setValue("Feather/2", forHTTPHeaderField: "User-Agent")
		var payload: Data?
		if let j = json {
			payload = try JSONSerialization.data(withJSONObject: j)
			r.setValue("application/json", forHTTPHeaderField: "Content-Type")
		} else if let b = body {
			payload = b
			r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
		}
		let idempotent = method == "GET" || method == "HEAD"
		var attempt = 0
		while true {
			attempt += 1
			do {
				let (data, resp) = try await send(r, payload: payload, sent: sent)
				guard let http = resp as? HTTPURLResponse else { throw SayoError(L("The signing server did not answer")) }
				if idempotent, [502, 503, 504, 520, 521, 522, 523, 524].contains(http.statusCode), attempt < 5 {
					try await backoff(attempt)
					continue
				}
				let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
				if http.statusCode == 401 { throw SayoError(L("The signing server refused the key. Check it in Settings → Signing Server.")) }
				if http.statusCode == 403 || (http.statusCode >= 500 && obj.isEmpty) {
					throw SayoError(LF("The signing server is unavailable (HTTP %ld)", http.statusCode))
				}
				return Response(status: http.statusCode, json: obj, http: http)
			} catch {
				if idempotent, isTransient(error), attempt < 5 {
					try await backoff(attempt)
					continue
				}
				throw error
			}
		}
	}

	private static func send(_ r: URLRequest, payload: Data?, sent: ((Int64) -> Void)?) async throws -> (Data, URLResponse) {
		let s = transport.session
		guard let p = payload else { return try await s.data(for: r) }
		return try await withCheckedThrowingContinuation { (c: CheckedContinuation<(Data, URLResponse), Error>) in
			var task: URLSessionUploadTask!
			task = s.uploadTask(with: r, from: p) { data, resp, err in
				transport.set(task.taskIdentifier, nil)
				if let e = err { c.resume(throwing: e); return }
				guard let resp else { c.resume(throwing: URLError(.badServerResponse)); return }
				c.resume(returning: (data ?? Data(), resp))
			}
			transport.set(task.taskIdentifier, sent)
			task.resume()
		}
	}

	static func ping() async throws -> Info {
		let r = try await request("GET", "/ping")
		guard r.status == 200, r.json["server"] as? String == "sayosign" else {
			throw SayoError(LF("The signing server is unavailable (HTTP %ld)", r.status))
		}
		return Info(version: r.json["version"] as? String ?? "?", queue: r.json["queue"] as? Int ?? 0,
					freeDisk: (r.json["free_disk"] as? NSNumber)?.int64Value ?? 0, ttl: r.json["ttl"] as? Int ?? 0)
	}

	// MARK: Files

	static func sha256(_ file: URL) throws -> String {
		let h = try FileHandle(forReadingFrom: file)
		defer { try? h.close() }
		var hasher = SHA256()
		while true {
			let d = try h.read(upToCount: 4 * 1024 * 1024) ?? Data()
			if d.isEmpty { break }
			hasher.update(data: d)
		}
		return hasher.finalize().map { String(format: "%02x", $0) }.joined()
	}

	/// Uploads a file unless the server has it already, resuming a part-done upload.
	/// Parts adapt to the network: about 12 s each (1–48 MB), so a slow or VPN uplink never sends
	/// a part long enough to time out (Cloudflare buffers each request whole). A failed part is
	/// retried with backoff from the offset the server reports; 8 failures in a row without any
	/// progress give up.
	static func upload(_ file: URL, sha known: String? = nil, progress: ((Double) -> Void)? = nil) async throws -> String {
		let sha: String
		if let known { sha = known } else { sha = try await Task.detached { try RemoteSigner.sha256(file) }.value }
		let total = FileManager.default.sayoFileSize(file)
		let head = try await request("HEAD", "/blobs/\(sha)")
		if head.status == 200 { progress?(1); return sha }
		var offset = Int64(head.http.value(forHTTPHeaderField: "X-Upload-Offset") ?? "0") ?? 0
		if offset > total { offset = 0 }
		let h = try FileHandle(forReadingFrom: file)
		defer { try? h.close() }
		let mb = 1024 * 1024
		var partSize = 4 * mb
		var failures = 0
		while offset < total || total == 0 {
			try Task.checkCancellation()
			try h.seek(toOffset: UInt64(offset))
			let part = try h.read(upToCount: partSize) ?? Data()
			let start = offset
			let began = Date()
			var err: Error?
			do {
				let r = try await request("PUT", "/blobs/\(sha)?offset=\(offset)&total=\(total)", body: part, timeout: 120) { sent in
					if total > 0 { progress?(Double(start + sent) / Double(total)) }
				}
				if r.json["complete"] as? Bool == true { break }
				if let o = (r.json["offset"] as? NSNumber)?.int64Value {
					if o > offset { failures = 0 }
					offset = o
					if r.status == 200 {
						let secs = max(0.3, Date().timeIntervalSince(began))
						let next = Int(Double(part.count) / secs * 12) / mb * mb
						partSize = min(48 * mb, max(mb, min(next, partSize * 2)))
					}
				} else if r.status >= 500 || r.status == 408 || r.status == 429 {
					err = SayoError(r.json["error"] as? String ?? "HTTP \(r.status)")
				} else {
					throw SayoError(r.json["error"] as? String ?? "HTTP \(r.status)")
				}
			} catch {
				guard isTransient(error) else { throw error }
				err = error
				partSize = max(mb, partSize / 2)
			}
			if let e = err {
				failures += 1
				if failures >= 8 { throw e }
				try await backoff(failures)
				let again = try await request("HEAD", "/blobs/\(sha)")
				if again.status == 200 { break }
				let o = Int64(again.http.value(forHTTPHeaderField: "X-Upload-Offset") ?? "0") ?? 0
				if o > offset { failures = 0 }
				offset = min(o, total)
			}
			if total == 0 { break }
		}
		progress?(1)
		return sha
	}

	/// An .app folder as an IPA (Payload/X.app), packed with fast deflate.
	static func packIPA(app: URL, workDir: URL, move: Bool) async throws -> URL {
		try await Task.detached {
			let fm = FileManager.default
			let payload = workDir.appendingPathComponent("Payload", isDirectory: true)
			try? fm.removeItem(at: payload)
			try fm.createDirectory(at: payload, withIntermediateDirectories: true)
			let dst = payload.appendingPathComponent(app.lastPathComponent)
			if move { try fm.moveItem(at: app, to: dst) } else { try fm.copyItem(at: app, to: dst) }
			let zip = workDir.appendingPathComponent("upload.zip")
			try? fm.removeItem(at: zip)
			try Zip.zipFiles(paths: [payload], zipFilePath: zip, password: nil, compression: .BestSpeed, progress: nil)
			try? fm.removeItem(at: payload)
			return zip
		}.value
	}

	// MARK: Remembered uploads and results

	/// Checksum of an imported app as uploaded, so signing it again only asks the server for it.
	static func rememberedSHA(for appUUID: String) -> String? {
		UserDefaults.standard.string(forKey: "Sayo.remoteSHA." + appUUID)
	}
	static func rememberSHA(_ sha: String, for appUUID: String) {
		UserDefaults.standard.set(sha, forKey: "Sayo.remoteSHA." + appUUID)
	}

	struct RemoteCopy: Codable {
		var manifest: String
		var ipa: String
		var expires: Date
		var installURL: URL? {
			guard expires > Date().addingTimeInterval(120) else { return nil }
			let enc = manifest.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? manifest
			return URL(string: "itms-services://?action=download-manifest&url=" + enc)
		}
	}

	private static let copiesKey = "Sayo.remoteCopies"
	static func remoteCopy(for signedUUID: String?) -> RemoteCopy? {
		guard let id = signedUUID,
			  let d = UserDefaults.standard.data(forKey: copiesKey),
			  let all = try? JSONDecoder().decode([String: RemoteCopy].self, from: d)
		else { return nil }
		return all[id]
	}
	static func saveRemoteCopy(_ c: RemoteCopy, for signedUUID: String) {
		var all: [String: RemoteCopy] = [:]
		if let d = UserDefaults.standard.data(forKey: copiesKey),
		   let v = try? JSONDecoder().decode([String: RemoteCopy].self, from: d) {
			all = v.filter { $0.value.expires > Date() }
		}
		all[signedUUID] = c
		UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: copiesKey)
	}

	static func stageName(_ s: String) -> String {
		switch s {
		case "prepare-local": return L("Modifying the app")
		case "pack": return L("Packing the app")
		case "upload": return L("Uploading to the server")
		case "queued": return L("Waiting in the server queue")
		case "fetch": return L("Server is downloading the IPA")
		case "unzip": return L("Server is unpacking")
		case "prepare": return L("Patching Info.plist")
		case "inject": return L("Injecting tweaks")
		case "sign": return L("Signing on the server")
		case "zip": return L("Packing IPA")
		default: return s
		}
	}

	// MARK: What the server can do itself

	/// Name inside Frameworks for a load path like @rpath/x.dylib or @executable_path/Frameworks/X.framework/X.
	static func frameworksName(_ path: String) -> String? {
		guard path.hasPrefix("@") else { return nil }
		let parts = path.split(separator: "/").map(String.init)
		if let fw = parts.first(where: { $0.hasSuffix(".framework") }) { return fw }
		return parts.last
	}

	/// Tweaks already in the app to take out, as file names in Frameworks; nil when some removal
	/// is something the server cannot do (a single PlugIn, a file outside Frameworks).
	static func serverRemovals(_ o: Options) -> [String]? {
		var names: [String] = []
		for p in o.disInjectionFiles {
			guard let n = frameworksName(p) else { return nil }
			names.append(n)
		}
		for f in o.removeFiles {
			let parts = f.split(separator: "/").map(String.init)
			guard parts.count == 2, parts[0] == "Frameworks" || parts[0] == L("Frameworks") else { return nil }
			names.append(parts[1])
		}
		var seen = Set<String>()
		return names.filter { seen.insert($0).inserted }
	}

	/// True when the server's own options cover everything these options ask for.
	static func serverCanApply(_ o: Options) -> Bool {
		if o.appAppearance != .default || o.proMotion || o.gameMode || o.ipadFullscreen || o.fileSharing
			|| o.removeProvisioning || o.mergeEntitlements || o.experiment_supportLiquidGlass
			|| o.experiment_disableLiquidGlass || o.experiment_replaceSubstrateWithEllekit { return false }
		if o.injectIntoExtensions && !o.injectionFiles.isEmpty { return false }
		// Feather also renames the app in every language's InfoPlist.strings.
		if o.appName != nil { return false }
		return serverRemovals(o) != nil
	}

	// MARK: Signing

	struct Result {
		var signedUUID: String
		var name: String
		var copy: RemoteCopy
	}

	@MainActor
	static func sign(
		app: AppInfoPresentable,
		options inOptions: Options,
		icon: UIImage?,
		certificate cert: CertificatePair,
		progress: @escaping @MainActor (Double, String) -> Void
	) async throws -> Result {
		guard isConfigured else { throw SayoError(L("Set up the signing server in Settings")) }
		guard
			let p12URL = Storage.shared.getFile(.certificate, from: cert),
			let provURL = Storage.shared.getFile(.provision, from: cert),
			let p12 = try? Data(contentsOf: p12URL),
			let profile = try? Data(contentsOf: provURL)
		else { throw SayoError(L("Cannot read the certificate files")) }
		guard let appDir = Storage.shared.getAppDirectory(for: app) else { throw SigningFileHandlerError.appNotFound }

		let options = inOptions
		let appUUID = app.uuid ?? UUID().uuidString
		let appName = options.appName ?? app.name ?? "App"
		// Always named: without it the server's signer takes an explicit profile's ID instead.
		let bundleID = (options.appIdentifier?.isEmpty == false ? options.appIdentifier : nil) ?? app.identifier ?? ""
		let origin = app.isSigned ? nil : Storage.shared.sourceMetadata(for: app)?.sourceAppDownloadURL
		let fm = FileManager.default
		let work = fm.temporaryDirectory.appendingPathComponent("SayoRemote_" + UUID().uuidString, isDirectory: true)
		try fm.createDirectory(at: work, withIntermediateDirectories: true)
		defer { try? fm.removeItem(at: work) }

		let keepAwake = UIApplication.shared.beginBackgroundTask(withName: "remote-sign") {}
		defer { UIApplication.shared.endBackgroundTask(keepAwake) }
		UIApplication.shared.isIdleTimerDisabled = true
		defer { UIApplication.shared.isIdleTimerDisabled = false }

		var spec: [String: Any] = [
			"identity": ["p12": p12.base64EncodedString(), "password": cert.password ?? ""],
			"profile": profile.base64EncodedString(),
			"title": appName
		]
		var serverStart = 0.05
		/// Re-uploads the IPA when the server lost it or could not fetch it.
		var uploadIPA: () async throws -> String

		if serverCanApply(options) {
			// The server patches, injects and signs; only small files go up besides the IPA.
			var o: [String: Any] = ["compression": 1]
			if !bundleID.isEmpty { o["bundle_id"] = bundleID }
			if let v = options.appVersion, !v.isEmpty { o["version"] = v; o["short_version"] = v }
			if options.minimumAppRequirement != .default { o["min_ios"] = options.minimumAppRequirement.rawValue }
			if options.itunesFileSharing { o["file_sharing"] = true }
			if options.removeURLScheme { o["remove_url_schemes"] = true }
			spec["options"] = o
			spec["remove_embedded"] = serverRemovals(options) ?? []
			if let icon, let png = icon.pngData() { spec["icon"] = png.base64EncodedString() }
			if let e = options.appEntitlementsFile, let d = try? Data(contentsOf: e) { spec["entitlements"] = d.base64EncodedString() }

			progress(0.02, "upload")
			var tweakRefs: [[String: Any]] = []
			for t in options.injectionFiles {
				let sha = try await upload(t)
				tweakRefs.append(["name": t.lastPathComponent, "sha": sha])
			}
			spec["tweaks"] = tweakRefs
			if !tweakRefs.isEmpty, let hook = Bundle.main.url(forResource: "SayoHook", withExtension: "zip") {
				let hookSHA = try await RemoteSigner.upload(hook)
				spec["hook"] = ["sha": hookSHA]
			}

			uploadIPA = {
				await progress(0.03, "pack")
				let zip = try await RemoteSigner.packIPA(app: appDir, workDir: work, move: false)
				defer { try? fm.removeItem(at: zip) }
				let sha = try await RemoteSigner.upload(zip) { f in Task { @MainActor in progress(0.05 + 0.4 * f, "upload") } }
				RemoteSigner.rememberSHA(sha, for: appUUID)
				serverStart = 0.45
				return sha
			}
			if let known = rememberedSHA(for: appUUID),
			   let head = try? await request("HEAD", "/blobs/\(known)"), head.status == 200 {
				spec["ipa"] = ["sha": known]
			} else if let origin, origin.scheme?.lowercased().hasPrefix("http") == true {
				spec["ipa"] = ["url": origin.absoluteString]
			} else {
				let sha = try await uploadIPA()
				spec["ipa"] = ["sha": sha]
			}
		} else {
			// Feather modifies the app here exactly as for local signing; the server only signs.
			progress(0.02, "prepare-local")
			let handler = SigningHandler(app: app, options: options)
			handler.appCertificate = cert
			handler.appIcon = icon
			handler.onlyPrepare = true
			try await handler.copy()
			try await handler.modify()
			guard let prepared = handler.preparedApp else { throw SigningFileHandlerError.appNotFound }
			if let e = handler.preparedEntitlements, let d = try? Data(contentsOf: e) {
				spec["entitlements"] = d.base64EncodedString()
			}
			progress(0.04, "pack")
			let zip = try await packIPA(app: prepared, workDir: work, move: true)
			try? await handler.clean()
			var o: [String: Any] = ["compression": 1]
			if !bundleID.isEmpty { o["bundle_id"] = bundleID }
			spec["options"] = o
			spec["tweaks"] = [[String: Any]]()
			let sha = try await upload(zip) { f in Task { @MainActor in progress(0.05 + 0.4 * f, "upload") } }
			serverStart = 0.45
			spec["ipa"] = ["sha": sha]
			uploadIPA = { try await RemoteSigner.upload(zip) { f in Task { @MainActor in progress(0.05 + 0.4 * f, "upload") } } }
		}

		var job: [String: Any] = [:]
		var attempts = 0
		while true {
			attempts += 1
			var r = try await request("POST", "/jobs", json: spec)
			if r.status == 409, let need = r.json["need"] as? [String] {
				// The server dropped an upload from its cache meanwhile.
				if let ipa = spec["ipa"] as? [String: String], let sha = ipa["sha"], need.contains(sha) {
					let again = try await uploadIPA()
					spec["ipa"] = ["sha": again]
				}
				for (i, t) in options.injectionFiles.enumerated() {
					if let refs = spec["tweaks"] as? [[String: Any]], i < refs.count, need.contains(refs[i]["sha"] as? String ?? "") {
						_ = try await upload(t)
					}
				}
				if let h = spec["hook"] as? [String: String], need.contains(h["sha"] ?? ""),
				   let hook = Bundle.main.url(forResource: "SayoHook", withExtension: "zip") {
					_ = try await upload(hook)
				}
				r = try await request("POST", "/jobs", json: spec)
			}
			guard r.status == 202, let id = r.json["id"] as? String else {
				throw SayoError(r.json["error"] as? String ?? LF("The signing server is unavailable (HTTP %ld)", r.status))
			}
			job = try await waitForJob(id, serverStart: serverStart, progress: progress)
			if job["state"] as? String == "done" { break }
			// The server could not fetch the source URL (login, expired link...): upload it instead.
			if job["error_code"] as? String == "fetch", attempts == 1, (spec["ipa"] as? [String: String])?["url"] != nil {
				let uploaded = try await uploadIPA()
				spec["ipa"] = ["sha": uploaded]
				continue
			}
			throw SayoError(L("Server") + ": " + (job["error"] as? String ?? L("Signing failed")))
		}

		guard
			let result = job["result"] as? [String: Any],
			let ipa = result["ipa_url"] as? String,
			let manifest = result["manifest_url"] as? String
		else { throw SayoError(L("Signing failed")) }
		let expires = (result["expires"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } ?? Date().addingTimeInterval(86400)
		let copy = RemoteCopy(manifest: manifest, ipa: ipa, expires: expires)
		let signedUUID = UUID().uuidString
		saveRemoteCopy(copy, for: signedUUID)
		progress(1, "done")
		return Result(signedUUID: signedUUID, name: result["name"] as? String ?? appName, copy: copy)
	}

	private static func waitForJob(_ id: String, serverStart: Double,
								   progress: @escaping @MainActor (Double, String) -> Void) async throws -> [String: Any] {
		var failures = 0
		while true {
			try await Task.sleep(nanoseconds: 800_000_000)
			let r: Response
			do {
				r = try await request("GET", "/jobs/\(id)")
				failures = 0
			} catch let e as URLError {
				failures += 1
				if failures > 15 { throw e }
				continue
			}
			guard r.status == 200 else { throw SayoError(r.json["error"] as? String ?? "HTTP \(r.status)") }
			let state = r.json["state"] as? String ?? ""
			let f = (r.json["progress"] as? NSNumber)?.doubleValue ?? 0
			let stage = state == "queued" ? "queued" : (r.json["stage"] as? String ?? "")
			await progress(serverStart + (0.95 - serverStart) * f, stage)
			if ["done", "error", "expired", "deleted"].contains(state) { return r.json }
		}
	}

	/// Brings the signed IPA from the server into Signed, like a locally signed app.
	@MainActor
	static func keepCopy(_ result: Result, of app: AppInfoPresentable, certificate: CertificatePair?) {
		let sourceUUID = app.uuid
		let source = app.source
		Task {
			do {
				guard let u = URL(string: result.copy.ipa) else { return }
				let file = try await SayoDownload.file(from: u)
				let fm = FileManager.default
				let work = fm.temporaryDirectory.appendingPathComponent("SayoCopy_" + UUID().uuidString, isDirectory: true)
				defer { try? fm.removeItem(at: work); try? fm.removeItem(at: file) }
				try fm.createDirectory(at: work, withIntermediateDirectories: true)
				let ipa = work.appendingPathComponent("signed.ipa")
				try fm.moveItem(at: file, to: ipa)
				Zip.addCustomFileExtension("ipa")
				try await Task.detached {
					try Zip.unzipFile(ipa, destination: work, overwrite: true, password: nil, progress: nil)
				}.value
				let payload = work.appendingPathComponent("Payload")
				guard let appName = try fm.contentsOfDirectory(atPath: payload.path).first(where: { $0.hasSuffix(".app") }) else {
					throw SayoError(L("The signed IPA has no app inside"))
				}
				let dest = fm.signed(result.signedUUID)
				try fm.createDirectory(at: dest, withIntermediateDirectories: true)
				let appURL = dest.appendingPathComponent(appName)
				try fm.moveItem(at: payload.appendingPathComponent(appName), to: appURL)
				let bundle = Bundle(url: appURL)
				Storage.shared.addSigned(
					uuid: result.signedUUID,
					source: source,
					certificate: certificate,
					appName: bundle?.name,
					appIdentifier: bundle?.bundleIdentifier,
					appVersion: bundle?.version,
					appIcon: bundle?.iconFileName
				) { _ in }
				if let sourceUUID {
					Storage.shared.copySourceMetadata(from: sourceUUID, to: result.signedUUID, kind: .signed)
				}
			} catch {
				SayoSettings.notify(title: L("Signing Server"), body: LF("Could not bring %@ into Signed: %@", result.name, error.localizedDescription))
			}
		}
	}
}
