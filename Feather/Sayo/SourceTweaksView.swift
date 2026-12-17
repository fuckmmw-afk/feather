//
//  SourceTweaksView.swift
//  Feather (fork)
//

import SwiftUI
import NimbleViews

/// Every tweak the sources offer: download, update, auto-update, delete; plus their settings.
struct SourceTweaksView: View {
	@StateObject private var store = TweakStore.shared
	@AppStorage(SayoSettings.autoUpdateTweaksKey) private var autoUpdate = true
	@AppStorage(SayoSettings.autoAttachTweaksKey) private var autoAttach = true
	@AppStorage(SayoSettings.backgroundRefreshKey) private var backgroundRefresh = true

	private var groups: [(String, [SourceTweak])] {
		var order: [String] = []
		var by: [String: [SourceTweak]] = [:]
		for t in store.available {
			if by[t.sourceName] == nil { order.append(t.sourceName) }
			by[t.sourceName, default: []].append(t)
		}
		return order.map { ($0, by[$0] ?? []) }
	}

	/// Downloaded tweaks no source lists any more.
	private var orphans: [InstalledTweak] {
		store.installed.filter { store.latest(for: $0) == nil }
	}

	var body: some View {
		NBList(L("Tweaks from Sources")) {
			NBSection(L("Settings")) {
				Toggle(isOn: $autoUpdate) {
					Label(L("Update tweaks automatically"), systemImage: "arrow.triangle.2.circlepath")
				}
				Toggle(isOn: $backgroundRefresh) {
					Label(L("Check in the background"), systemImage: "clock.arrow.circlepath")
				}
				.disabled(!autoUpdate)
				Toggle(isOn: $autoAttach) {
					Label(L("Attach to their apps when signing"), systemImage: "link")
				}
			} footer: {
				Text(L("Sources list tweaks in a \"tweaks\" array (with \"targets\" bundle IDs), in an app's own \"tweaks\", or as apps whose file is a .dylib/.deb. A new version or link means an update."))
			}

			if store.available.isEmpty && orphans.isEmpty {
				NBSection(L("Tweaks")) {
					Text(store.refreshing ? L("Checking sources…") : L("Your sources list no tweaks."))
						.font(.footnote)
						.foregroundColor(.secondary)
				}
			}

			let g = groups
			ForEach(g.indices, id: \.self) { k in
				let tweaks = g[k].1
				NBSection(g[k].0, secondary: tweaks.count.description) {
					ForEach(tweaks) { t in
						SourceTweakRow(tweak: t)
					}
				}
			}

			if !orphans.isEmpty {
				NBSection(L("No longer in sources")) {
					ForEach(orphans) { i in
						Label("\(i.name) \(i.version)", systemImage: "puzzlepiece.extension")
							.swipeActions {
								Button(role: .destructive) { store.remove(i) } label: { Label(L("Delete"), systemImage: "trash") }
							}
					}
				}
			}
		}
		.toolbar {
			NBToolbarButton(systemImage: "arrow.clockwise", style: .icon, placement: .topBarTrailing, isDisabled: store.refreshing) {
				Task { await store.refresh() }
			}
		}
		.refreshable { await store.refresh() }
		.task { await store.refreshIfStale() }
		.onChange(of: backgroundRefresh) { _ in SayoBackgroundRefresh.schedule() }
		.onChange(of: autoUpdate) { _ in SayoBackgroundRefresh.schedule() }
		.alert(L("Tweaks"), isPresented: Binding(get: { store.lastError != nil }, set: { if !$0 { store.lastError = nil } })) {
			Button(L("OK"), role: .cancel) {}
		} message: {
			Text(store.lastError ?? "")
		}
	}
}

struct SourceTweakRow: View {
	@ObservedObject private var store = TweakStore.shared
	let tweak: SourceTweak

	private var targetsText: String {
		tweak.isForAnyApp ? L("Any app") : tweak.targets.joined(separator: ", ")
	}

	var body: some View {
		let inst = store.installedRecord(tweak)
		HStack(spacing: 12) {
			VStack(alignment: .leading, spacing: 2) {
				Text(tweak.name).font(.body)
				Text([tweak.version, targetsText].filter { !$0.isEmpty }.joined(separator: " · "))
					.font(.caption)
					.foregroundColor(.secondary)
					.lineLimit(2)
				if !tweak.description.isEmpty {
					Text(tweak.description).font(.caption2).foregroundColor(.secondary).lineLimit(3)
				}
				if let i = inst {
					Text(store.hasUpdate(i) ? LF("Downloaded %@, update available", i.version) : LF("Downloaded %@", i.version))
						.font(.caption2)
						.foregroundColor(store.hasUpdate(i) ? .orange : .green)
				}
			}
			Spacer()
			if let f = store.downloading[tweak.identifier] {
				ProgressView(value: f).frame(width: 44)
			} else if let i = inst {
				if store.hasUpdate(i) {
					Button(L("Update")) { Task { await store.install(tweak) } }.buttonStyle(.borderedProminent)
				} else {
					Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
				}
			} else {
				Button(L("Get")) { Task { await store.install(tweak) } }.buttonStyle(.bordered)
			}
		}
		.contextMenu {
			if let i = inst {
				Button {
					store.setAutoUpdate(i, !i.autoUpdate)
				} label: {
					Label(i.autoUpdate ? L("Stop auto-updating") : L("Auto-update"), systemImage: "arrow.triangle.2.circlepath")
				}
				Button { Task { await store.install(tweak) } } label: {
					Label(L("Download again"), systemImage: "arrow.down.circle")
				}
				Button(role: .destructive) { store.remove(i) } label: { Label(L("Delete"), systemImage: "trash") }
			}
			Button { UIPasteboard.general.string = tweak.downloadURL } label: {
				Label(L("Copy Link"), systemImage: "doc.on.doc")
			}
		}
		.swipeActions {
			if let i = inst {
				Button(role: .destructive) { store.remove(i) } label: { Label(L("Delete"), systemImage: "trash") }
			}
		}
	}
}

/// Inside the signing window's Tweaks screen: source tweaks for this app, each can be
/// switched on, downloaded or updated in place.
struct SigningSourceTweaksSection: View {
	@ObservedObject private var store = TweakStore.shared
	let bundleID: String?
	@Binding var selected: [String]

	var body: some View {
		let list = store.tweaks(for: bundleID)
		let anyApp = store.installed.filter { $0.targets.contains("*") || !$0.fits(bundleID) }
		NBSection(L("From Sources")) {
			if list.isEmpty && anyApp.isEmpty {
				Text(L("Your sources have no tweaks for this app."))
					.font(.footnote)
					.foregroundColor(.secondary)
			}
			ForEach(list) { t in
				row(t)
			}
			let updatable = list.compactMap { store.installedRecord($0) }.filter { store.hasUpdate($0) }
			if updatable.count > 1 {
				Button {
					Task { for i in updatable { if let l = store.latest(for: i) { await store.install(l) } } }
				} label: {
					Label(LF("Update all (%ld)", updatable.count), systemImage: "arrow.down.circle")
				}
			}
		} footer: {
			Text(L("Switched-on tweaks are injected when signing. A tweak already inside the app with the same file name is replaced."))
		}
		if !anyApp.isEmpty {
			NBSection(L("Other Downloaded Tweaks")) {
				ForEach(anyApp) { i in
					Toggle(isOn: binding(i.identifier)) {
						VStack(alignment: .leading) {
							Text(i.name)
							Text(i.version).font(.caption).foregroundColor(.secondary)
						}
					}
				}
			}
		}
	}

	@ViewBuilder
	private func row(_ t: SourceTweak) -> some View {
		let inst = store.installedRecord(t)
		HStack {
			if inst != nil {
				Toggle(isOn: binding(t.identifier)) { label(t, inst) }
			} else {
				label(t, nil)
				Spacer()
			}
			if let f = store.downloading[t.identifier] {
				ProgressView(value: f).frame(width: 40)
			} else if inst == nil {
				Button(L("Get")) {
					Task {
						if await store.install(t), !selected.contains(t.identifier) { selected.append(t.identifier) }
					}
				}
				.buttonStyle(.bordered)
			} else if let i = inst, store.hasUpdate(i) {
				Button {
					Task { await store.install(t) }
				} label: {
					Image(systemName: "arrow.down.circle.fill")
				}
				.buttonStyle(.borderless)
			}
		}
	}

	private func label(_ t: SourceTweak, _ i: InstalledTweak?) -> some View {
		VStack(alignment: .leading, spacing: 2) {
			Text(t.name)
			if let i, store.hasUpdate(i) {
				Text("\(i.version) → \(t.version)").font(.caption).foregroundColor(.orange)
			} else {
				Text(i?.version ?? t.version).font(.caption).foregroundColor(.secondary)
			}
		}
	}

	private func binding(_ id: String) -> Binding<Bool> {
		Binding(
			get: { selected.contains(id) },
			set: { on in
				if on { if !selected.contains(id) { selected.append(id) } } else { selected.removeAll { $0 == id } }
			}
		)
	}
}
