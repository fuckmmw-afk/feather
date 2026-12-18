//
//  TelegramFilesView.swift
//  Feather (fork)
//
//  Settings → Files from Telegram, and Library → + → Import from Telegram.
//

import SwiftUI
import NimbleViews

struct TelegramFilesView: View {
	@StateObject private var tg = TelegramFiles.shared
	@State private var phone = ""
	@State private var code = ""
	@State private var password = ""
	@State private var email = ""
	@State private var busy = false
	@State private var filter = ""
	@State private var confirmLogout = false

	var body: some View {
		NBList(L("Files from Telegram")) {
			switch tg.state {
			case .off, .starting, .loggingOut:
				Section {
					HStack {
						ProgressView()
						Text(L("Connecting to Telegram…")).foregroundColor(.secondary)
					}
				}
			case .needsKeys:
				keysSection
			case .waitPhone:
				signInSection(
					title: L("Phone Number"),
					footer: L("Sign in to your Telegram account and Feather will find every IPA in your channels, groups and chats. The session stays only on this iPhone."),
					field: TextField("+7 900 000 00 00", text: $phone).keyboardType(.phonePad),
					button: L("Get Code")
				) { await tg.sendPhone(phone) }
			case .waitCode(let hint):
				signInSection(
					title: L("Code"),
					footer: hint,
					field: TextField(L("Code"), text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode),
					button: L("Sign In")
				) { await tg.sendCode(code) }
			case .waitPassword(let hint):
				signInSection(
					title: L("Two-Step Verification"),
					footer: hint.isEmpty ? L("Your account has a cloud password.") : L("Hint: ") + hint,
					field: SecureField(L("Password"), text: $password),
					button: L("Sign In")
				) { await tg.sendPassword(password) }
			case .waitEmail:
				signInSection(
					title: L("Email"),
					footer: L("Telegram asks for an email address to send sign-in codes to."),
					field: TextField("name@example.com", text: $email).keyboardType(.emailAddress).textInputAutocapitalization(.never),
					button: L("Continue")
				) { await tg.sendEmail(email) }
			case .waitEmailCode(let pattern):
				signInSection(
					title: L("Code"),
					footer: L("The code was sent to ") + pattern,
					field: TextField(L("Code"), text: $code).keyboardType(.numberPad),
					button: L("Sign In")
				) { await tg.sendEmailCode(code) }
			case .unsupported(let text):
				Section {
					Text(text).foregroundColor(.secondary)
				}
			case .ready:
				filesSections
			}

			if let e = tg.lastError {
				Section {
					Text(e).foregroundColor(.red).font(.footnote)
				}
			}

			if tg.state == .ready {
				NBSection(L("Account")) {
					if !tg.me.isEmpty {
						Label(tg.me, systemImage: "person.crop.circle")
					}
					Button(role: .destructive) {
						confirmLogout = true
					} label: {
						Label(L("Sign Out"), systemImage: "rectangle.portrait.and.arrow.right")
					}
				}
			}
		}
		.searchable(text: $filter, prompt: L("Filter"))
		.refreshable { await tg.search() }
		.toolbar {
			if tg.state == .ready {
				ToolbarItem(placement: .navigationBarTrailing) {
					if tg.searching {
						ProgressView()
					} else {
						Button {
							Task { await tg.search() }
						} label: {
							Image(systemName: "arrow.clockwise")
						}
					}
				}
			}
		}
		.alert(L("Sign out of Telegram?"), isPresented: $confirmLogout) {
			Button(L("Sign Out"), role: .destructive) { Task { await tg.logOut() } }
			Button(.localized("Cancel"), role: .cancel) {}
		}
		.onAppear { tg.start() }
	}

	// MARK: Sign in

	@ViewBuilder
	private func signInSection<F: View>(title: String, footer: String, field: F, button: String,
										action: @escaping () async -> Void) -> some View {
		NBSection(title) {
			field
				.autocorrectionDisabled()
			Button {
				busy = true
				Task {
					await action()
					busy = false
				}
			} label: {
				HStack {
					Text(button)
					Spacer()
					if busy { ProgressView() }
				}
			}
			.disabled(busy)
		} footer: {
			Text(footer)
		}
	}

	@ViewBuilder
	private var keysSection: some View {
		TelegramKeysSection()
		Section {
			Button(L("Connect")) { tg.retryStart() }
		}
	}

	// MARK: Files

	private var shown: [TGFile] {
		let q = filter.trimmingCharacters(in: .whitespaces)
		guard !q.isEmpty else { return tg.files }
		return tg.files.filter {
			$0.fileName.localizedCaseInsensitiveContains(q) || $0.chatTitle.localizedCaseInsensitiveContains(q)
				|| $0.caption.localizedCaseInsensitiveContains(q)
		}
	}

	@ViewBuilder
	private var filesSections: some View {
		Section {
			Picker(L("Where"), selection: $tg.scope) {
				ForEach(TelegramFiles.Scope.allCases) { Text($0.title).tag($0) }
			}
			.pickerStyle(.segmented)
		}
		NBSection(tg.files.isEmpty ? L("IPA Files") : LF("IPA Files: %d", shown.count)) {
			if tg.files.isEmpty {
				if tg.searching {
					HStack {
						ProgressView()
						Text(L("Searching your chats…")).foregroundColor(.secondary)
					}
				} else {
					Text(L("No IPA files found.")).foregroundColor(.secondary)
				}
			}
			ForEach(shown) { f in
				TelegramFileRow(file: f, tg: tg)
			}
			if tg.canLoadMore && filter.isEmpty {
				Button {
					Task { await tg.loadMore() }
				} label: {
					HStack {
						Text(L("Load More"))
						Spacer()
						if tg.searching { ProgressView() }
					}
				}
				.disabled(tg.searching)
			}
		} footer: {
			Text(L("Tap a file to download it into the Library. The downloaded copy in Telegram's cache is deleted after import."))
		}
	}
}

struct TelegramFileRow: View {
	let file: TGFile
	@ObservedObject var tg: TelegramFiles

	private static let dateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .none
		return f
	}()

	var body: some View {
		let progress = tg.progress[file.fileID]
		let importing = tg.importing.contains(file.fileID)
		Button {
			if progress != nil {
				tg.cancel(file)
			} else if !importing {
				tg.download(file)
			}
		} label: {
			HStack(spacing: 12) {
				Image(systemName: file.isChannel ? "megaphone.fill" : "doc.zipper")
					.foregroundColor(.accentColor)
					.frame(width: 28)
				VStack(alignment: .leading, spacing: 3) {
					Text(file.fileName)
						.foregroundColor(.primary)
						.lineLimit(2)
					Text([file.chatTitle,
						  ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file),
						  Self.dateFormat.string(from: file.date)]
						.filter { !$0.isEmpty }.joined(separator: " · "))
						.font(.caption)
						.foregroundColor(.secondary)
						.lineLimit(1)
					if let progress {
						ProgressView(value: progress)
						Text(LF("Downloading %d%% — tap to cancel", Int(progress * 100)))
							.font(.caption2)
							.foregroundColor(.secondary)
					} else if importing {
						Text(L("Importing…")).font(.caption2).foregroundColor(.secondary)
					}
				}
				Spacer()
				if progress == nil && !importing {
					Image(systemName: "arrow.down.circle")
						.foregroundColor(.accentColor)
				}
			}
		}
		.contextMenu {
			if !file.caption.isEmpty {
				Text(file.caption)
			}
		}
	}
}

/// Your own api_id / api_hash from my.telegram.org, when the build has none or Telegram rejects it.
struct TelegramKeysSection: View {
	@AppStorage(TelegramFiles.apiIDKey) private var apiID = 0
	@AppStorage(TelegramFiles.apiHashKey) private var apiHash = ""

	var body: some View {
		NBSection(L("Telegram API Key")) {
			TextField("api_id", value: $apiID, format: .number.grouping(.never))
				.keyboardType(.numberPad)
			TextField("api_hash", text: $apiHash)
				.textInputAutocapitalization(.never)
				.autocorrectionDisabled()
		} footer: {
			Text(L("Create an app at my.telegram.org → API development tools and paste its api_id and api_hash. Leave empty to use the key built into Feather."))
		}
	}
}
