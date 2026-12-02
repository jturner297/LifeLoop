import SwiftUI
import MapKit

struct GroupsView: View {
    @Environment(UserProfile.self) private var profile
    @State private var creating = false
    @State private var joining = false
    @State private var account = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text(profile.cloudStatus).font(.callout).foregroundStyle(.secondary)
                if profile.isSignedIn {
                    HStack {
                        Button("Create family", systemImage: "plus") { creating = true }
                            .buttonStyle(.borderedProminent)
                            .tint(LoopStyle.green)
                            .foregroundStyle(LoopStyle.darkInk)
                        Button("Join family", systemImage: "person.badge.plus") { joining = true }
                            .buttonStyle(.bordered)
                            .tint(LoopStyle.green)
                    }
                } else {
                    Button("Sign in to your family") { account = true }
                        .buttonStyle(.borderedProminent)
                        .tint(LoopStyle.green)
                        .foregroundStyle(LoopStyle.darkInk)
                }
                if profile.groups.isEmpty {
                    ContentUnavailableView("Your family starts here", systemImage: "person.2", description: Text("Create a family or join with an invitation code."))
                }
                ForEach(profile.groups) { group in
                    if let manager = profile.managers[group.id] {
                        NavigationLink { GroupDetailView(group: group, manager: manager) } label: {
                            HStack {
                                Image(systemName: "person.2.fill").foregroundStyle(LoopStyle.green)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(group.name).font(.headline)
                                    Text(profile.role(in: group.id)?.rawValue.capitalized ?? "Member").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                            }.loopCard()
                        }.buttonStyle(.plain)
                    }
                }
            }.padding(24).frame(maxWidth: 720)
        }.loopPage().navigationTitle("Groups")
            .task { await profile.refreshFamilies() }
            .refreshable { await profile.refreshFamilies() }
            .sheet(isPresented: $creating) { GroupEditor(isCreating: true) }
            .sheet(isPresented: $joining) { GroupEditor(isCreating: false) }
            .sheet(isPresented: $account) { AccountSetupView { account = false } }
    }
}

struct GroupEditor: View {
    @Environment(UserProfile.self) private var profile
    @Environment(\.dismiss) private var dismiss
    let isCreating: Bool
    @State private var name = ""
    @State private var code = ""
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Family nickname (only on this phone)", text: $name)
                    if !isCreating {
                        TextField("Invitation code", text: $code).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    }
                    Text("You’ll appear as \(profile.name) to this family.")
                    Text(isCreating ? "You’ll become the creator and receive an invitation code to share." : "Your invitation code is verified before you join.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let error { Text(error).foregroundStyle(.red) }
                    if busy { ProgressView() }
                }.disabled(busy)
            }.loopPage().navigationTitle(isCreating ? "Create family" : "Join family")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(isCreating ? "Create" : "Join") {
                            busy = true
                            Task {
                                defer { busy = false }
                                do {
                                    if isCreating { try await profile.createGroup(nickname: name) }
                                    else { try await profile.joinGroup(nickname: name, code: code) }
                                    dismiss()
                                } catch { self.error = error.localizedDescription }
                            }
                        }.disabled(busy || profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!isCreating && code.isEmpty))
                    }
                }
        }.interactiveDismissDisabled(busy)
    }
}

struct GroupDetailView: View {
    @Environment(UserProfile.self) private var profile
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DevMode.storageKey) private var isDevModeEnabled = false
    let group: LoopGroup
    @ObservedObject var manager: FamilyDeviceManager
    @State private var leave = false
    @State private var renaming = false
    @State private var editedName = ""

    private var groupName: String { profile.groups.first { $0.id == group.id }?.name ?? group.name }
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Invite your people").font(.headline)
                    Text(group.id).font(.title2.monospaced()).textSelection(.enabled)
                    ShareLink(item: group.id) { Label("Share invitation code", systemImage: "square.and.arrow.up") }
                        .tint(LoopStyle.green)
                }.loopCard()
                NavigationLink { FamilyMembersView(group: group) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "person.2.fill").foregroundStyle(LoopStyle.green)
                        Text("Members & roles").foregroundStyle(LoopStyle.ink)
                    }.loopCard()
                }
                NavigationLink { FamilyContactsView(group: group) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "phone.fill").foregroundStyle(LoopStyle.green)
                        Text("Emergency call contacts").foregroundStyle(LoopStyle.ink)
                    }.loopCard()
                }
                NavigationLink { GroupSharingView(manager: manager) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "slider.horizontal.3").foregroundStyle(LoopStyle.green)
                        Text("Shared devices").foregroundStyle(LoopStyle.ink)
                    }.loopCard()
                }
                FamilyAlertsView(manager: manager)
                MemberListSection(manager: manager, title: "Shared devices", search: "")
                if isDevModeEnabled {
                    Text(manager.syncStatus).font(.footnote).foregroundStyle(.secondary)
                }
                if profile.role(in: group.id) != .creator {
                    Button("Leave family", role: .destructive) { leave = true }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }.padding(24).frame(maxWidth: 720)
        }.loopPage().navigationTitle(groupName)
            .toolbar {
                Button("Rename group", systemImage: "pencil") {
                    editedName = groupName
                    renaming = true
                }
            }
            .alert("Rename group", isPresented: $renaming) {
                TextField("Group name", text: $editedName)
                Button("Save") { profile.renameGroup(group, name: editedName) }
                    .disabled(editedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This nickname is saved on this phone.")
            }
            .task { await manager.refreshFamilyDevices() }
            .refreshable { await manager.refreshFamilyDevices() }
            .confirmationDialog("Leave this family? Your shared contacts and devices will be removed from this family.", isPresented: $leave, titleVisibility: .visible) {
                Button("Leave family", role: .destructive) {
                    Task {
                        do { try await profile.leaveGroup(group); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }
            }
    }
}

struct GroupSharingView: View {
    @Environment(UserProfile.self) private var profile
    @EnvironmentObject private var bleMonitor: BLEMonitor
    @ObservedObject var manager: FamilyDeviceManager
    @State private var deviceToRemove: FamilyDeviceSnapshot?

    private var isCreator: Bool {
        profile.role(in: manager.groupCode) == .creator
    }

    var body: some View {
        Form {
            Section {
                ForEach(bleMonitor.knownDevices) { device in
                    Toggle(device.name, isOn: Binding(get: { manager.linkedDeviceIDs.contains(device.id) }, set: { desired in
                        if desired != manager.linkedDeviceIDs.contains(device.id) { manager.toggleLink(for: device) }
                    }))
                }
                if bleMonitor.knownDevices.isEmpty { Text("Connect a device in the Devices tab first.") }
            } header: { Text("Share my Bluetooth devices") } footer: {
                Text("Profile settings control location and device information for all groups.")
            }

            Section {
                if manager.familyDevices.isEmpty {
                    Text("No devices are currently in this family group.")
                        .foregroundStyle(.secondary)
                }
                ForEach(manager.familyDevices) { member in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(member.displayName).font(.headline)
                            if !member.ownerName.isEmpty {
                                Text(member.ownerName).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if isCreator {
                            Button(role: .destructive) {
                                deviceToRemove = member
                            } label: {
                                Label("Remove", systemImage: "trash")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .swipeActions {
                        if isCreator {
                            Button("Remove", role: .destructive) {
                                deviceToRemove = member
                            }
                        }
                    }
                }
            } header: { Text("Devices in this family") } footer: {
                Text("Remove any device you no longer want shown in this family group.")
            }
        }
        .loopPage()
        .navigationTitle("Shared devices")
        .alert(
            "Remove this device from the family?",
            isPresented: Binding(
                get: { deviceToRemove != nil },
                set: { if !$0 { deviceToRemove = nil } }
            )
        ) {
            Button("Remove", role: .destructive) {
                if let target = deviceToRemove {
                    manager.removeDevice(deviceID: target.id)
                }
                deviceToRemove = nil
            }
            Button("Cancel", role: .cancel) {
                deviceToRemove = nil
            }
        } message: {
            Text("This will remove \(deviceToRemove?.displayName ?? "the device") from this family group.")
        }
    }
}

fileprivate func isFamilyDeviceCharging(_ member: FamilyDeviceSnapshot, bleMonitor: BLEMonitor, isOnline: Bool) -> Bool {
    if let localStatus = bleMonitor.deviceStatuses[member.id], localStatus.isConnected {
        return localStatus.lifeLoopState.isCharging || localStatus.lifeLoopState.state == 7
    }
    return isOnline && member.state == 7
}

struct MemberListSection: View {
    @Environment(UserProfile.self) private var profile
    @EnvironmentObject private var bleMonitor: BLEMonitor
    @ObservedObject var manager: FamilyDeviceManager
    let title: String
    let search: String
    @State private var deviceToRemove: FamilyDeviceSnapshot?

    private var isCreator: Bool {
        profile.role(in: manager.groupCode) == .creator
    }

    private var members: [FamilyDeviceSnapshot] {
        manager.familyDevices.filter { search.isEmpty || $0.displayName.localizedCaseInsensitiveContains(search) || $0.ownerName.localizedCaseInsensitiveContains(search) }
    }

    private func isDeviceOnline(_ member: FamilyDeviceSnapshot) -> Bool {
        if let localStatus = bleMonitor.deviceStatuses[member.id] {
            return localStatus.isConnected
        }
        guard member.isOnline, let updated = member.lastUpdated else { return false }
        return Date().timeIntervalSince(updated) < 20
    }

    private func latestBPM(for member: FamilyDeviceSnapshot) -> Float {
        if let localStatus = bleMonitor.deviceStatuses[member.id], localStatus.isConnected {
            return localStatus.lifeLoopState.bpm
        }
        return isDeviceOnline(member) ? member.bpm : 0
    }

    private func effectiveState(for member: FamilyDeviceSnapshot) -> Int {
        if let localStatus = bleMonitor.deviceStatuses[member.id], localStatus.isConnected, localStatus.lifeLoopState.state != 0 {
            return localStatus.lifeLoopState.state
        }
        if manager.activeCheckIns[member.id]?.status == "PENDING" && member.state == 0 {
            return 5
        }
        return member.state
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title3.bold())
            if members.isEmpty {
                Text(manager.isSyncing ? "Updating members…" : "No shared devices to show.")
                    .foregroundStyle(.secondary).loopCard()
            }
            ForEach(members) { member in
                let online = isDeviceOnline(member)
                let bpm = latestBPM(for: member)
                let state = effectiveState(for: member)
                let charging = isFamilyDeviceCharging(member, bleMonitor: bleMonitor, isOnline: online)
                let bpmLabel = (online && bpm > 0) ? "\(Int(bpm.rounded())) bpm" : "— bpm"
                let stateLabel: String = {
                    if state == 4 || state == 3 { return "Needs attention" }
                    if state == 5 { return "Check-in pending" }
                    if charging { return "Charging" }
                    if state == 6 { return "Sleep Mode" }
                    if state == 0 { return "Normal" }
                    return "Needs attention"
                }()
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        NavigationLink {
                            MemberInfoView(memberID: member.id, manager: manager)
                        } label: {
                            HStack(spacing: 14) {
                                ProfileAvatar(name: member.ownerName.isEmpty ? member.displayName : member.ownerName, size: 56)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(member.ownerName.isEmpty ? member.displayName : member.ownerName)
                                        .font(.headline)
                                        .lineLimit(1)
                                    Text(member.displayName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text(online ? "\(bpmLabel) · \(stateLabel)" : "Offline")
                                        .font(.subheadline)
                                        .foregroundStyle(online ? LoopStyle.green : .secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)

                        if isCreator {
                            Button(role: .destructive) {
                                deviceToRemove = member
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.red)
                                    .padding(8)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(member.displayName) from family")
                        }
                    }
                    if charging {
                        HStack(spacing: 8) {
                            AppleChargingBatteryView(battery: 100, showPercentage: false)
                            Text("Charging in progress")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color(red: 0.20, green: 0.78, blue: 0.35))
                        }
                    }
                }
                .loopCard()
                .contextMenu {
                    if isCreator {
                        Button(role: .destructive) {
                            deviceToRemove = member
                        } label: {
                            Label("Remove from family", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .alert(
            "Remove this device from your family?",
            isPresented: Binding(
                get: { deviceToRemove != nil },
                set: { if !$0 { deviceToRemove = nil } }
            )
        ) {
            Button("Remove", role: .destructive) {
                if let target = deviceToRemove {
                    manager.removeDevice(deviceID: target.id)
                }
                deviceToRemove = nil
            }
            Button("Cancel", role: .cancel) {
                deviceToRemove = nil
            }
        } message: {
            Text("This will remove \(deviceToRemove?.displayName ?? "the device") from this family group.")
        }
    }
}

struct GroupMapSection: View {
    @ObservedObject var manager: FamilyDeviceManager
    let title: String
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Map {
                ForEach(manager.familyDevices) { member in
                    if member.isLocationShared && (member.latitude != 0 || member.longitude != 0) {
                        Marker(member.displayName, coordinate: CLLocationCoordinate2D(latitude: member.latitude, longitude: member.longitude))
                    }
                }
            }.frame(height: 260).clipShape(RoundedRectangle(cornerRadius: 24))
        }
    }
}

struct MemberInfoView: View {
    @Environment(UserProfile.self) private var profile
    @EnvironmentObject private var bleMonitor: BLEMonitor
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DevMode.storageKey) private var isDevModeEnabled = false
    let memberID: String
    @ObservedObject var manager: FamilyDeviceManager
    @State private var cancel = false
    @State private var removeMemberDevice = false

    private var isCreator: Bool {
        profile.role(in: manager.groupCode) == .creator
    }

    private var member: FamilyDeviceSnapshot? { manager.familyDevices.first { $0.id == memberID } }

    private func isDeviceOnline(_ member: FamilyDeviceSnapshot) -> Bool {
        if let localStatus = bleMonitor.deviceStatuses[member.id] {
            return localStatus.isConnected
        }
        guard member.isOnline, let updated = member.lastUpdated else { return false }
        return Date().timeIntervalSince(updated) < 20
    }

    private func latestBPM(for member: FamilyDeviceSnapshot) -> Float {
        if let localStatus = bleMonitor.deviceStatuses[member.id], localStatus.isConnected {
            return localStatus.lifeLoopState.bpm
        }
        return isDeviceOnline(member) ? member.bpm : 0
    }

    private func effectiveState(for member: FamilyDeviceSnapshot) -> Int {
        if let localStatus = bleMonitor.deviceStatuses[member.id], localStatus.isConnected, localStatus.lifeLoopState.state != 0 {
            return localStatus.lifeLoopState.state
        }
        if manager.activeCheckIns[member.id]?.status == "PENDING" && member.state == 0 {
            return 5
        }
        return member.state
    }

    private func streetAddressText(for member: FamilyDeviceSnapshot) -> String {
        guard member.isLocationShared, member.latitude != 0 || member.longitude != 0 else {
            return "Location not shared"
        }
        return manager.addressCache[member.id] ?? "Resolving street address…"
    }

    var body: some View {
        ScrollView {
            if let member {
                let online = isDeviceOnline(member)
                let bpm = latestBPM(for: member)
                let state = effectiveState(for: member)
                let charging = isFamilyDeviceCharging(member, bleMonitor: bleMonitor, isOnline: online)
                let addressText = streetAddressText(for: member)
                VStack(alignment: .leading, spacing: 24) {
                    ProfileAvatar(name: member.ownerName, size: 100)
                        .frame(maxWidth: .infinity).padding(30)
                        .background(LoopStyle.mint, in: RoundedRectangle(cornerRadius: 24))
                    Text(member.ownerName.isEmpty ? member.displayName : member.ownerName).font(.largeTitle.bold())
                    Text(member.displayName).foregroundStyle(.secondary)
                    Label(addressText, systemImage: "mappin.and.ellipse")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    
                    HStack {
                        metric((online && bpm > 0) ? "\(Int(bpm.rounded())) bpm" : "—", title: "Heart rate")
                        metric(online ? "Online" : "Offline", title: "Connection")
                    }

                    if charging {
                        HStack(spacing: 12) {
                            AppleChargingBatteryView(battery: 100, showPercentage: false)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Device is Charging")
                                    .font(.headline)
                                Text("Charging is currently in progress.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .loopCard()
                        .overlay(
                            RoundedRectangle(cornerRadius: 22)
                                .stroke(Color(red: 0.20, green: 0.78, blue: 0.35).opacity(0.6), lineWidth: 1.5)
                        )
                    }
                    
                    // NEW CHECK-IN BUTTON
                    Button {
                        Task { await manager.requestCheckIn(for: member.id) }
                    } label: {
                        Label("Send 'Check-In' Ping", systemImage: "waveform.path.ecg")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LoopStyle.green)
                    .foregroundStyle(LoopStyle.darkInk)

                    if let checkIn = manager.activeCheckIns[member.id] {
                        let isSafe = checkIn.status == "SAFE" && state != 5
                        let requester = (checkIn.initiatorName.isEmpty || checkIn.initiatorName.caseInsensitiveCompare("Unknown") == .orderedSame) ? "A family member" : checkIn.initiatorName
                        HStack(spacing: 10) {
                            Image(systemName: isSafe ? "checkmark.circle.fill" : "clock.badge.exclamationmark")
                                .foregroundStyle(isSafe ? LoopStyle.green : .orange)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(isSafe ? "Check-In Confirmed (SAFE)" : "Check-In Pending…")
                                    .font(.subheadline.bold())
                                Text(isSafe ? "Wearer acknowledged the check-in. You can send a new check-in anytime." : "Requested by \(requester). Waiting for button press.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if isSafe {
                                Button("Clear") {
                                    manager.clearResolvedCheckIn(for: member.id)
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                                .tint(LoopStyle.accent)
                            }
                        }
                        .loopCard()
                    } else if state == 5 {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.badge.exclamationmark")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Check-In Pending…")
                                    .font(.subheadline.bold())
                                Text("Waiting for wearer to press the button on their device.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .loopCard()
                    }
                    
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Street Address", systemImage: "location.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(LoopStyle.green)
                        Text(addressText)
                            .font(.headline)
                            .foregroundStyle(LoopStyle.ink)
                            .textSelection(.enabled)
                    }
                    .loopCard()

                    MemberMap(name: member.displayName, latitude: member.latitude, longitude: member.longitude, shared: member.isLocationShared)
                    Text("Latest update").font(.title3.bold())
                    VStack(alignment: .leading, spacing: 8) {
                        Text(state == 4 ? "EMERGENCY" : state == 5 ? "CHECK-IN PING ACTIVE" : (state == 7 || charging) ? "Charging in Progress ⚡︎" : state == 6 ? "Sleep Mode" : state == 2 ? "FALL DETECTED" : state == 0 ? "Normal" : "Device state \(state)").font(.headline)
                        if let updated = member.lastUpdated {
                            Text(updated, format: .dateTime.month().day().year().hour().minute()).foregroundStyle(.secondary)
                        } else { Text("No update received").foregroundStyle(.secondary) }
                    }.loopCard()
                    FamilyAlertsView(manager: manager, deviceID: member.id)
                    if isDevModeEnabled {
                        Text(manager.syncStatus).font(.footnote).foregroundStyle(.secondary)
                    }

                    if isCreator {
                        Button(role: .destructive) {
                            removeMemberDevice = true
                        } label: {
                            Label("Remove from this family", systemImage: "trash")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .padding(.top, 8)
                    }
                }.padding(24).frame(maxWidth: 720)
            } else {
                ContentUnavailableView("Member unavailable", systemImage: "person.crop.circle.badge.questionmark")
            }
        }.loopPage().navigationTitle("Member info").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if member != nil && isCreator {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .destructive) {
                            removeMemberDevice = true
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
                        }
                        .accessibilityLabel("Remove from this family")
                    }
                }
            }
            .task(id: memberID) {
                if let member {
                    manager.resolveAddress(for: member)
                }
                while !Task.isCancelled {
                    await manager.refreshFamilyDevices(force: true)
                    if let member {
                        manager.resolveAddress(for: member)
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            .refreshable { await manager.refreshFamilyDevices() }
            .confirmationDialog("Request cancellation for this member?", isPresented: $cancel, titleVisibility: .visible) {
                Button("Request cancellation", role: .destructive) {
                    if let member { Task { await manager.cancelEmergency(for: member) } }
                }
            }
            .alert("Remove this device from your family?", isPresented: $removeMemberDevice) {
                Button("Remove", role: .destructive) {
                    manager.removeDevice(deviceID: memberID)
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This device will stop sharing telemetry with this family group.")
            }
    }

    private func metric(_ value: String, title: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(value).font(.title3.bold())
            Text(title).font(.subheadline).foregroundStyle(.secondary)
        }.loopCard()
    }
}
