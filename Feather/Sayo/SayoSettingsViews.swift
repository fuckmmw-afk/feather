//
//  SayoSettingsViews.swift
//  Feather (fork)
//

import SwiftUI
import NimbleViews

/// Settings → Signing Server.
struct RemoteSigningSettingsView: View {
	@AppStorage(SayoSettings.remoteSigningKey) private var remoteSigning = false
	@AppStorage(SayoSettings.remoteKeepCopyKey) private var keepCopy = true
	@AppStorage(SayoSettings.remoteServerKey) private var server = SayoSettings.defaultRemoteServer
	@State private var key = RemoteSigner.key
	@State private var status: String?
	@State private var checking = false

	var body: some View {
		NBList(L("Signing Server")) {
			NBSection(L("Server")) {
				TextField(L("Server address"), text: $server)
					.keyboardType(.URL)
					.textInputAutocapitalization(.never)
					.autocorrectionDisabled()
				SecureField(L("Key"), text: $key)
					.textInputAutocapitalization(.never)
					.autocorrectionDisabled()
					.onChange(of: key) { RemoteSigner.key = $0 }
				Button {
					check()
				} label: {
					HStack {
						Label(L("Check Connection"), systemImage: "network")
						Spacer()
						if checking { ProgressView() }
					}
				}
				.disabled(checking)
				if let status {
					Text(status).font(.footnote).foregroundColor(.secondary)
				}
			} footer: {
				Text(L("A SayoSign server (sayosign_server.py) signs apps for you: the iPhone sends the certificate, profile and options, the server fetches the IPA from its source by itself or takes it from the iPhone, and the signed app installs straight from the server. A link feather://server?url=…&key=… fills this in."))
			}
			NBSection(L("Signing")) {
				Toggle(isOn: $remoteSigning) {
					Label(L("Sign on the server by default"), systemImage: "server.rack")
				}
				Toggle(isOn: $keepCopy) {
					Label(L("Keep a copy in Signed"), systemImage: "square.and.arrow.down.on.square")
				}
			} footer: {
				Text(L("The switch in the signing window chooses for each app. Server links work for about 48 hours; the copy in Signed stays."))
			}
		}
	}

	private func check() {
		checking = true
		status = nil
		Task {
			do {
				let i = try await RemoteSigner.ping()
				status = LF("Connected: server %@, queue %ld, free %@", i.version, i.queue,
							ByteCountFormatter.string(fromByteCount: i.freeDisk, countStyle: .file))
			} catch {
				status = error.localizedDescription
			}
			checking = false
		}
	}
}

/// Settings → Received Files: what "Share" / "Open in" handed to the app.
struct IncomingLogView: View {
	@State private var text = IncomingLog.text

	var body: some View {
		NBList(L("Received Files")) {
			Section {
				if text.isEmpty {
					Text(L("Nothing received yet.")).font(.footnote).foregroundColor(.secondary)
				} else {
					Text(text)
						.font(.system(.caption, design: .monospaced))
						.textSelection(.enabled)
				}
			} footer: {
				Text(L("Files shared to Feather are recognised by their contents: an IPA without the .ipa extension is imported too, a .dylib/.deb goes to Documents/Tweaks."))
			}
			Section {
				Button(L("Copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
					.disabled(text.isEmpty)
				Button(L("Clear"), systemImage: "trash", role: .destructive) {
					IncomingLog.clear()
					text = ""
				}
				.disabled(text.isEmpty)
			}
		}
		.onAppear { text = IncomingLog.text }
	}
}

/// The fork's own section in Settings.
struct SayoSettingsSection: View {
	var body: some View {
		NBSection(L("Fork Features")) {
			NavigationLink(destination: SourceTweaksView()) {
				Label(L("Tweaks from Sources"), systemImage: "puzzlepiece.extension")
			}
			NavigationLink(destination: RemoteSigningSettingsView()) {
				Label(L("Signing Server"), systemImage: "server.rack")
			}
			NavigationLink(destination: TelegramFilesView()) {
				Label(L("Files from Telegram"), systemImage: "paperplane")
			}
			NavigationLink(destination: IncomingLogView()) {
				Label(L("Received Files"), systemImage: "tray.and.arrow.down")
			}
		} footer: {
			Text(L("Tweaks pulled and updated from sources, signing on your own server, and a log of files shared to the app."))
		}
	}
}
