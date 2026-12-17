//
//  SigningOptionsDylibSharedView.swift
//  Feather
//
//  Created by samara on 19.04.2025.
//

import SwiftUI
import NimbleViews
import Zsign

// MARK: - View
struct SigningDylibView: View {
	@State private var _dylibs: [String] = []
	@State private var _hiddenDylibCount: Int = 0
	@ObservedObject private var _tweakStore = TweakStore.shared
	
	var app: AppInfoPresentable
	@Binding var options: Options?
	
	var body: some View {
		NBList(.localized("Dylibs"), type: .list) {
			Section {
				ForEach(_dylibs, id: \.self) { dylib in
					SigningToggleCellView(
						title: dylib,
						options: $options,
						arrayKeyPath: \.disInjectionFiles
					)
				}
			}
			.disabled(options == nil)
			
			// Fork: tweaks inside the app that a source ships a version of.
			let matches = _dylibs.compactMap { d -> (String, SourceTweak)? in
				guard let t = _tweakStore.sourceTweak(forFileName: (d as NSString).lastPathComponent) else { return nil }
				return (d, t)
			}
			if !matches.isEmpty, options != nil {
				NBSection(L("Newer in Sources")) {
					ForEach(matches.indices, id: \.self) { i in
						_replaceRow(path: matches[i].0, tweak: matches[i].1)
					}
				} footer: {
					Text(L("Replace takes the tweak out of the app and injects the source version instead."))
				}
			}
			
			NBSection(.localized("Hidden")) {
				Text(verbatim: .localized("%lld required system dylibs not shown.", arguments: _hiddenDylibCount))
					.font(.footnote)
					.foregroundColor(.disabled())
			}
		}
		.onAppear(perform: _loadDylibs)
	}
}

// MARK: - Extension: View
extension SigningDylibView {
	@ViewBuilder
	private func _replaceRow(path: String, tweak: SourceTweak) -> some View {
		let name = (path as NSString).lastPathComponent
		let chosen = options?.sayoSourceTweaks.contains(tweak.identifier) ?? false
		HStack {
			VStack(alignment: .leading, spacing: 2) {
				Text(name)
				Text("→ \(tweak.name) \(tweak.version)").font(.caption).foregroundColor(.secondary)
			}
			Spacer()
			if _tweakStore.downloading[tweak.identifier] != nil {
				ProgressView()
			} else if chosen {
				Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
			} else {
				Button(L("Replace")) {
					Task { await _replace(path: path, with: tweak) }
				}
				.buttonStyle(.bordered)
			}
		}
	}
	
	@MainActor
	private func _replace(path: String, with tweak: SourceTweak) async {
		if _tweakStore.installedRecord(tweak) == nil || _tweakStore.installedRecord(tweak).map({ _tweakStore.hasUpdate($0) }) == true {
			guard await _tweakStore.install(tweak) else { return }
		}
		guard let inst = _tweakStore.installedRecord(tweak), options != nil else { return }
		let name = (path as NSString).lastPathComponent
		// Same file name: TweakHandler overwrites it. Another name: the old one is taken out.
		if name.caseInsensitiveCompare(inst.file) != .orderedSame {
			if !(options?.disInjectionFiles.contains(path) ?? true) { options?.disInjectionFiles.append(path) }
			let file = "Frameworks/\(name)"
			if !(options?.removeFiles.contains(file) ?? true) { options?.removeFiles.append(file) }
		}
		if !(options?.sayoSourceTweaks.contains(tweak.identifier) ?? true) {
			options?.sayoSourceTweaks.append(tweak.identifier)
		}
	}
	
	private func _loadDylibs() {
		guard let path = Storage.shared.getAppDirectory(for: app) else { return }
		
		let bundle = Bundle(url: path)
		let execPath = path.appendingPathComponent(bundle?.exec ?? "").relativePath
		
		let allDylibs = Zsign.listDylibs(appExecutable: execPath).map { $0 as String }
		
		_dylibs = allDylibs.filter { $0.hasPrefix("@rpath") || $0.hasPrefix("@executable_path") }
		_hiddenDylibCount = allDylibs.count - _dylibs.count
	}
}
