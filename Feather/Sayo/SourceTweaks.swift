//
//  SourceTweaks.swift
//  Feather (fork)
//
//  Tweaks (.dylib / .deb) pulled from sources: listed, downloaded into Documents/Tweaks,
//  kept up to date, and attached when signing the apps they are meant for.
//
//  A source lists tweaks in any of three ways:
//   - a top-level `tweaks` array; each entry names its apps in `targets` (bundle IDs, "*" = any app);
//   - an app's own `tweaks` array (targets default to that app's bundle ID);
//   - an `apps` entry whose download is a .dylib/.deb (or `"type": "tweak"`).
//  A tweak updates when its `version` or its download URL changes.
//

import Foundation
import UIKit
import Combine

struct SourceTweak: Codable, Hashable, Identifiable {
	var id: String { sourceURL + "|" + identifier }
	var sourceURL: String
	var sourceName: String
	var identifier: String
	var name: String
	var developer: String
	var description: String
	var iconURL: String
	var version: String
	var date: String
	var downloadURL: String
	var size: Int64
	/// Bundle IDs of the apps this tweak is meant for ("*" = any app).
	var targets: [String]

	func fits(_ bundleID: String?) -> Bool {
		guard let b = bundleID, !b.isEmpty else { return false }
		return targets.contains { $0 == "*" || $0.caseInsensitiveCompare(b) == .orderedSame }
	}
	var isForAnyApp: Bool { targets.contains("*") }
}

/// A tweak downloaded from a source.
struct InstalledTweak: Codable, Hashable, Identifiable {
	var id: String { identifier }
	var identifier: String
	var sourceURL: String
	var name: String
	var version: String
	/// File name inside Documents/Tweaks.
	var file: String
	var downloadURL: String
	var targets: [String]
	var autoUpdate: Bool
	var updated: Date

	func fits(_ bundleID: String?) -> Bool {
		guard let b = bundleID, !b.isEmpty else { return false }
		return targets.contains { $0 == "*" || $0.caseInsensitiveCompare(b) == .orderedSame }
	}
}

// MARK: - Parser

enum SourceTweakParser {
	static func str(_ d: [String: Any], _ keys: [String]) -> String {
		for k in keys {
			if let s = d[k] as? String, !s.isEmpty { return s }
			if let n = d[k] as? NSNumber { return n.stringValue }
		}
		return ""
	}

	static func int(_ d: [String: Any], _ keys: [String]) -> Int64 {
		for k in keys {
			if let n = d[k] as? NSNumber { return n.int64Value }
			if let s = d[k] as? String, let n = Int64(s) { return n }
		}
		return 0
	}

	static func strings(_ d: [String: Any], _ keys: [String]) -> [String] {
		for k in keys {
			if let a = d[k] as? [String], !a.isEmpty { return a }
			if let s = d[k] as? String, !s.isEmpty {
				return s.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
			}
		}
		return []
	}

	static let tweakExtensions: Set<String> = ["dylib", "deb"]

	static func isTweakURL(_ s: String) -> Bool {
		guard let u = URL(string: s) else { return false }
		return tweakExtensions.contains(u.pathExtension.lowercased())
	}

	static func parseTweak(_ t: [String: Any], source: String, sourceName: String, defaultTargets: [String]) -> SourceTweak? {
		let versions = t["versions"] as? [[String: Any]] ?? []
		let latest = versions.first ?? [:]
		var download = str(latest, ["downloadURL", "down"])
		if download.isEmpty { download = str(t, ["downloadURL", "down", "download", "url", "link"]) }
		if download.isEmpty { return nil }
		let name = str(t, ["name", "Name"])
		var ident = str(t, ["identifier", "bundleIdentifier", "bundleID", "bundleId", "package", "id"])
		if ident.isEmpty { ident = name.isEmpty ? (URL(string: download)?.lastPathComponent ?? download) : name.lowercased() }
		var version = str(latest, ["version"])
		if version.isEmpty { version = str(t, ["version", "Version"]) }
		var date = str(latest, ["date"])
		if date.isEmpty { date = str(t, ["versionDate", "date"]) }
		var desc = str(t, ["localizedDescription", "description", "versionDescription", "subtitle"])
		if desc.isEmpty { desc = str(latest, ["localizedDescription"]) }
		var size = int(latest, ["size"])
		if size == 0 { size = int(t, ["size"]) }
		var targets = strings(t, ["targets", "targetBundleIDs", "targetBundleIdentifiers", "bundleIDs", "for", "target"])
		if targets.isEmpty { targets = defaultTargets }
		return SourceTweak(
			sourceURL: source, sourceName: sourceName, identifier: ident,
			name: name.isEmpty ? (URL(string: download)?.deletingPathExtension().lastPathComponent ?? ident) : name,
			developer: str(t, ["developerName", "dev", "developer", "author"]),
			description: desc, iconURL: str(t, ["iconURL", "icon", "iconUrl"]),
			version: version, date: date, downloadURL: download, size: size, targets: targets
		)
	}

	static func parse(_ json: Any, source: URL) -> [SourceTweak] {
		var root: [String: Any] = [:]
		var appsRaw: [[String: Any]] = []
		if let d = json as? [String: Any] {
			root = d
			if let a = d["apps"] as? [[String: Any]] { appsRaw = a }
			else if let a = d["Apps"] as? [[String: Any]] { appsRaw = a }
		} else if let a = json as? [[String: Any]] {
			appsRaw = a
		}
		let meta = root["META"] as? [String: Any] ?? [:]
		var sourceName = str(root, ["name", "Name"])
		if sourceName.isEmpty { sourceName = str(meta, ["repoName", "name"]) }
		if sourceName.isEmpty { sourceName = source.host ?? "Source" }
		let src = source.absoluteString
		var tweaks: [SourceTweak] = []
		for t in (root["tweaks"] as? [[String: Any]]) ?? (root["Tweaks"] as? [[String: Any]]) ?? [] {
			if let tw = parseTweak(t, source: src, sourceName: sourceName, defaultTargets: []) { tweaks.append(tw) }
		}
		for a in appsRaw {
			let versions = a["versions"] as? [[String: Any]] ?? []
			let latest = versions.first ?? [:]
			var download = str(latest, ["downloadURL", "down"])
			if download.isEmpty { download = str(a, ["downloadURL", "down", "download", "url", "link"]) }
			let bundleID = str(a, ["bundleIdentifier", "bundleID", "bundleId"])
			let kind = str(a, ["type", "kind"]).lowercased()
			if !download.isEmpty, isTweakURL(download) || kind == "tweak" || kind == "dylib" {
				if let tw = parseTweak(a, source: src, sourceName: sourceName, defaultTargets: []) { tweaks.append(tw) }
				continue
			}
			for t in (a["tweaks"] as? [[String: Any]]) ?? [] {
				if let tw = parseTweak(t, source: src, sourceName: sourceName, defaultTargets: bundleID.isEmpty ? [] : [bundleID]) {
					tweaks.append(tw)
				}
			}
		}
		// One entry per identifier: the first listing wins.
		var seen = Set<String>()
		return tweaks.filter { seen.insert($0.identifier).inserted }
	}
}

// MARK: - Store

@MainActor
final class TweakStore: ObservableObject {
	static let shared = TweakStore()

	@Published private(set) var available: [SourceTweak] = []
	@Published private(set) var installed: [InstalledTweak] = []
	/// Identifiers being downloaded, with progress 0…1.
	@Published private(set) var downloading: [String: Double] = [:]
	@Published private(set) var refreshing = false
	@Published var lastError: String?

	private var lastCheck: Date?
	private let fm = FileManager.default
	private let availableKey = "Sayo.sourceTweaks"
	private let installedKey = "Sayo.installedTweaks"

	private init() {
		let d = UserDefaults.standard
		if let data = d.data(forKey: availableKey), let v = try? JSONDecoder().decode([SourceTweak].self, from: data) { available = v }
		if let data = d.data(forKey: installedKey), let v = try? JSONDecoder().decode([InstalledTweak].self, from: data) { installed = v }
		try? fm.createDirectory(at: fm.sourceTweaks, withIntermediateDirectories: true)
		// Drop records whose file was deleted by hand.
		installed.removeAll { !fm.fileExists(atPath: fileURL($0).path) }
	}

	private func save() {
		let d = UserDefaults.standard
		d.set(try? JSONEncoder().encode(available), forKey: availableKey)
		d.set(try? JSONEncoder().encode(installed), forKey: installedKey)
	}

	// MARK: Lookups

	func installedRecord(_ t: SourceTweak) -> InstalledTweak? {
		installed.first { $0.identifier == t.identifier }
	}

	func installedRecord(file name: String) -> InstalledTweak? {
		installed.first { $0.file.caseInsensitiveCompare(name) == .orderedSame }
	}

	/// The listing for an installed tweak: its own source first, then any source with the same identifier.
	func latest(for i: InstalledTweak) -> SourceTweak? {
		let all = available.filter { $0.identifier == i.identifier }
		return all.first { $0.sourceURL == i.sourceURL } ?? all.first
	}

	func hasUpdate(_ i: InstalledTweak) -> Bool {
		guard let l = latest(for: i) else { return false }
		return l.version != i.version || l.downloadURL != i.downloadURL
	}

	func fileURL(_ i: InstalledTweak) -> URL { fm.sourceTweaks.appendingPathComponent(i.file) }

	/// Source tweaks meant for this app (any-app tweaks only if downloaded).
	func tweaks(for bundleID: String?) -> [SourceTweak] {
		available.filter { $0.fits(bundleID) && (!$0.isForAnyApp || installedRecord($0) != nil) }
	}

	/// Downloaded tweaks meant for this app, auto-selected when signing it.
	func autoSelected(for bundleID: String?) -> [InstalledTweak] {
		installed.filter { $0.fits(bundleID) && !$0.targets.contains("*") }
	}

	/// The source tweak that ships a file of this name (for tweaks already inside an app).
	func sourceTweak(forFileName name: String) -> SourceTweak? {
		let stem = Self.tweakStem(name)
		if let i = installed.first(where: { Self.tweakStem($0.file) == stem }) { return latest(for: i) }
		return available.first { Self.tweakStem(expectedFileName($0)) == stem }
	}

	// MARK: File names

	/// The file name a tweak is saved under: the link's name without a "-<version>" suffix,
	/// so the name inside the app stays the same from version to version.
	func tweakFileName(_ t: SourceTweak, ext: String) -> String {
		let url = URL(string: t.downloadURL)
		var base = url?.deletingPathExtension().lastPathComponent ?? ""
		if base.isEmpty || base == "/" { base = t.name }
		base = base.replacingOccurrences(of: "/", with: "-")
		if !t.version.isEmpty, base.count > t.version.count + 1, base.hasSuffix("-" + t.version) {
			base = String(base.dropLast(t.version.count + 1))
		}
		return base + "." + ext
	}

	func expectedFileName(_ t: SourceTweak) -> String {
		if let i = installedRecord(t) { return i.file }
		let ext = URL(string: t.downloadURL)?.pathExtension.lowercased() ?? ""
		return tweakFileName(t, ext: ext == "deb" ? "deb" : "dylib")
	}

	/// "Aura-0.4.3-7bb4993.dylib", "Aura 0.4.2.dylib" and "aura.dylib" are all "aura".
	nonisolated static func tweakStem(_ fileName: String) -> String {
		var s = (fileName as NSString).deletingPathExtension.lowercased()
		if let r = s.range(of: #"[-_ ]v?\d+(\.\d+)*([-_.][0-9a-z]+)*$"#, options: .regularExpression) {
			s.removeSubrange(r)
		}
		return s.trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
	}

	// MARK: Refresh

	/// Reads every source again and picks up tweak updates (when auto-update is on).
	func refresh(updating: Bool = true) async {
		guard !refreshing else { return }
		refreshing = true
		defer { refreshing = false }
		let sources = Storage.shared.getSources().compactMap { $0.sourceURL }
		var all: [SourceTweak] = []
		var failed: Set<String> = []
		await withTaskGroup(of: (URL, [SourceTweak]?).self) { group in
			for u in sources {
				group.addTask {
					var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
					r.setValue("Feather/2", forHTTPHeaderField: "User-Agent")
					guard
						let res = try? await URLSession.shared.data(for: r),
						(res.1 as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
						let json = try? JSONSerialization.jsonObject(with: res.0)
					else { return (u, nil) }
					return (u, SourceTweakParser.parse(json, source: u))
				}
			}
			for await (u, list) in group {
				if let list { all += list } else { failed.insert(u.absoluteString) }
			}
		}
		// A source that could not be read keeps its last known tweaks.
		all += available.filter { failed.contains($0.sourceURL) }
		let order = sources.map(\.absoluteString)
		all.sort { (order.firstIndex(of: $0.sourceURL) ?? 0, $0.name.lowercased()) < (order.firstIndex(of: $1.sourceURL) ?? 0, $1.name.lowercased()) }
		available = all
		lastCheck = Date()
		save()
		if updating, SayoSettings.autoUpdateTweaks { await updateAll(quiet: true) }
	}

	/// When the app becomes active: at most every 30 minutes.
	func refreshIfStale() async {
		if let l = lastCheck, Date().timeIntervalSince(l) < 1800 { return }
		guard !Storage.shared.getSources().isEmpty else { return }
		await refresh()
	}

	// MARK: Download

	/// Downloads (or re-downloads) a tweak into Documents/Tweaks.
	@discardableResult
	func install(_ t: SourceTweak, quiet: Bool = false) async -> Bool {
		guard downloading[t.identifier] == nil else { return false }
		guard let url = URL(string: t.downloadURL) else {
			if !quiet { lastError = L("Invalid URL") }
			return false
		}
		if !quiet { SayoSettings.askForNotifications() }
		downloading[t.identifier] = 0
		defer { downloading[t.identifier] = nil }
		do {
			let id = t.identifier
			let file = try await SayoDownload.file(from: url) { f in
				Task { @MainActor in
					if TweakStore.shared.downloading[id] != nil { TweakStore.shared.downloading[id] = f }
				}
			}
			defer { try? fm.removeItem(at: file) }
			try finish(file, t)
			return true
		} catch {
			lastError = "\(t.name): \(error.localizedDescription)"
			return false
		}
	}

	/// Puts a downloaded file in place of the tweak's previous version and drops older copies.
	private func finish(_ file: URL, _ t: SourceTweak) throws {
		guard let ext = FileKind.sniff(file), ext == "dylib" || ext == "deb" else {
			throw SayoError(LF("%@ is not a .dylib or .deb", t.name))
		}
		try fm.createDirectory(at: fm.sourceTweaks, withIntermediateDirectories: true)
		let fileName = tweakFileName(t, ext: ext)
		let dst = fm.sourceTweaks.appendingPathComponent(fileName)
		let previous = installedRecord(t)
		try? fm.removeItem(at: dst)
		try fm.moveItem(at: file, to: dst)
		if let p = previous, p.file != fileName { try? fm.removeItem(at: fileURL(p)) }
		removeOlderCopies(of: fileName)
		let record = InstalledTweak(
			identifier: t.identifier, sourceURL: t.sourceURL, name: t.name, version: t.version,
			file: fileName, downloadURL: t.downloadURL, targets: t.targets,
			autoUpdate: previous?.autoUpdate ?? true, updated: Date()
		)
		installed.removeAll { $0.identifier == t.identifier || $0.file == fileName }
		installed.append(record)
		save()
	}

	/// Deletes saved files that are older copies of the same tweak, unless another tweak owns them.
	private func removeOlderCopies(of fileName: String) {
		let stem = Self.tweakStem(fileName)
		let ext = (fileName as NSString).pathExtension.lowercased()
		let owned = Set(installed.map(\.file))
		for f in (try? fm.contentsOfDirectory(atPath: fm.sourceTweaks.path)) ?? [] where f != fileName && !owned.contains(f) {
			if (f as NSString).pathExtension.lowercased() == ext, Self.tweakStem(f) == stem {
				try? fm.removeItem(at: fm.sourceTweaks.appendingPathComponent(f))
			}
		}
	}

	func remove(_ i: InstalledTweak) {
		try? fm.removeItem(at: fileURL(i))
		installed.removeAll { $0.identifier == i.identifier }
		save()
	}

	func setAutoUpdate(_ i: InstalledTweak, _ on: Bool) {
		guard let k = installed.firstIndex(where: { $0.identifier == i.identifier }) else { return }
		installed[k].autoUpdate = on
		save()
	}

	/// Fetches newer versions of every auto-updating tweak; tells about them.
	func updateAll(quiet: Bool) async {
		var updated: [String] = []
		for i in installed where (i.autoUpdate || !quiet) && hasUpdate(i) {
			if let l = latest(for: i), await install(l, quiet: true) {
				updated.append(l.version.isEmpty ? l.name : "\(l.name) \(l.version)")
			}
		}
		guard !updated.isEmpty else { return }
		SayoSettings.notify(title: L("Tweaks updated"), body: updated.joined(separator: ", "))
	}

	/// With an app from a source: that app's own tweaks, so they are ready when it is signed.
	func fetchTweaks(forApp bundleID: String?) {
		guard SayoSettings.autoAttachTweaks, let b = bundleID, !b.isEmpty else { return }
		let wanted = available.filter { $0.fits(b) && !$0.isForAnyApp }
		guard !wanted.isEmpty else { return }
		Task {
			for t in wanted {
				if let i = installedRecord(t), !hasUpdate(i) { continue }
				await install(t, quiet: true)
			}
		}
	}

	/// Copies for TweakHandler (it moves the files it injects).
	func stagedCopies(of tweaks: [InstalledTweak]) -> [URL] {
		tweaks.compactMap { i in
			let src = fileURL(i)
			guard fm.fileExists(atPath: src.path) else { return nil }
			let dir = fm.temporaryDirectory.appendingPathComponent("FeatherTweak_\(UUID().uuidString)", isDirectory: true)
			try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
			let dst = dir.appendingPathComponent(i.file)
			guard (try? fm.copyItem(at: src, to: dst)) != nil else { return nil }
			return dst
		}
	}
}

// MARK: - Download with progress

/// One file over HTTP(S) with progress; resumes a broken transfer a few times.
final class SayoDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
	private var continuation: CheckedContinuation<URL, Error>?
	private let progress: (Double) -> Void
	private lazy var session: URLSession = {
		let c = URLSessionConfiguration.default
		c.urlCache = nil
		c.timeoutIntervalForRequest = 120
		c.httpAdditionalHeaders = ["User-Agent": "Feather/2"]
		return URLSession(configuration: c, delegate: self, delegateQueue: nil)
	}()

	private init(progress: @escaping (Double) -> Void) {
		self.progress = progress
	}

	static func file(from url: URL, progress: @escaping (Double) -> Void = { _ in }) async throws -> URL {
		var resume: Data?
		var attempt = 0
		while true {
			let d = SayoDownload(progress: progress)
			defer { d.session.finishTasksAndInvalidate() }
			do {
				return try await d.start(url, resume: resume)
			} catch {
				let e = error as NSError
				attempt += 1
				guard e.domain == NSURLErrorDomain, e.code != NSURLErrorCancelled, attempt < 4 else { throw error }
				resume = e.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
				try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
			}
		}
	}

	private func start(_ url: URL, resume: Data?) async throws -> URL {
		try await withCheckedThrowingContinuation { c in
			continuation = c
			let task = resume.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
			task.resume()
		}
	}

	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
					totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
		if totalBytesExpectedToWrite > 0 { progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
	}

	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
		if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
			continuation?.resume(throwing: SayoError("HTTP \(http.statusCode)"))
			continuation = nil
			return
		}
		let dst = FileManager.default.temporaryDirectory.appendingPathComponent("SayoDL_" + UUID().uuidString)
		do {
			try FileManager.default.moveItem(at: location, to: dst)
			continuation?.resume(returning: dst)
		} catch {
			continuation?.resume(throwing: error)
		}
		continuation = nil
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		if let e = error {
			continuation?.resume(throwing: e)
			continuation = nil
		}
	}
}
