import Foundation
import CoreLocation
import Amplify

struct MemberEvent: Identifiable, Codable {
    let id: UUID
    let deviceID: String
    let title: String
    let date: Date
}

@MainActor
final class FamilyDeviceManager: ObservableObject {
    @Published var groupCode: String
    @Published private(set) var linkedDeviceIDs: Set<String>
    @Published private(set) var removedDeviceIDs: Set<String>
    @Published private(set) var familyDevices: [FamilyDeviceSnapshot] = []
    @Published private(set) var recentEvents: [MemberEvent] = []
    @Published private(set) var alerts: [CloudAlert] = []
    @Published private(set) var addressCache: [String: String] = [:]
    @Published private(set) var syncStatus = "Ready to sync"
    @Published private(set) var isSyncing = false
    @Published private(set) var activeAlert: CloudAlert?
    @Published private(set) var emergencyError: String?
    @Published private(set) var activeCheckIns: [String: CloudCheckIn] = [:]
    @Published private(set) var incomingPing: CloudCheckIn?

    private let apiClient: FamilyAPIClient
    private let linkedKey: String
    private let removedKey: String
    private let checkInsKey: String
    private var lastRefresh: Date?
    private var lastUploads: [String: Date] = [:]
    private var lastUploadedStates: [String: Int] = [:]
    private var lastUploadedBPMs: [String: Float] = [:]
    private var connectedInSession: Set<String> = []
    private var pendingCheckInSentAt: [String: Date] = [:]
    private var observedHardwarePingDevices: Set<String> = []
    private var uploading: Set<String> = []
    private var geocodingIDs: Set<String> = []
    private var lastLocations: [String: CLLocation] = [:]
    private var lastGeocodeAttempts: [String: Date] = [:]
    private var pendingInput: StartEmergencyInput?
    private var checkInSubscriptionTask: Task<Void, Never>?
    private var activeCheckInSequence: AmplifyAsyncThrowingSequence<GraphQLSubscriptionEvent<CloudCheckIn>>?
    private var alertSubscriptionTask: Task<Void, Never>?
    private var activeAlertSequence: AmplifyAsyncThrowingSequence<GraphQLSubscriptionEvent<CloudAlert>>?
    private var handledCheckInIDs: Set<String> = []
    private var linkedDeviceKeys: Set<String> = []
    nonisolated(unsafe) private var pingAckObserver: NSObjectProtocol?

    init(apiClient: FamilyAPIClient = .shared, groupCode: String? = nil) {
        self.apiClient = apiClient
        let code = groupCode ?? ""
        self.groupCode = code
        linkedKey = "com.lifeloop.family.linkedDeviceIDs." + code
        removedKey = "com.lifeloop.family.removedDeviceIDs." + code
        checkInsKey = "checkin.active." + code
        linkedDeviceIDs = Set(UserDefaults.standard.stringArray(forKey: linkedKey) ?? [])
        removedDeviceIDs = Set(UserDefaults.standard.stringArray(forKey: removedKey) ?? [])
        if let data = UserDefaults.standard.data(forKey: "emergency.active." + code) {
            activeAlert = try? JSONDecoder().decode(CloudAlert.self, from: data)
        }
        if let data = UserDefaults.standard.data(forKey: checkInsKey),
           let savedCheckIns = try? JSONDecoder().decode([String: CloudCheckIn].self, from: data) {
            activeCheckIns = savedCheckIns
            for checkIn in savedCheckIns.values {
                handledCheckInIDs.insert(checkIn.checkInID)
            }
        }
        pingAckObserver = NotificationCenter.default.addObserver(
            forName: .lifeLoopPingAcknowledged,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let deviceID = notification.userInfo?["deviceID"] as? String else { return }
            Task { @MainActor in
                await self.acknowledgeCheckInIfNeeded(for: deviceID)
            }
        }
    }

    deinit {
        if let pingAckObserver {
            NotificationCenter.default.removeObserver(pingAckObserver)
        }
    }

    var hasGroup: Bool { !groupCode.isEmpty }
    private var isSignedIn: Bool { UserDefaults.standard.bool(forKey: "cloud.isSignedIn") }
    private var sharesInformation: Bool { UserDefaults.standard.object(forKey: "profile.shareDeviceInformation") as? Bool ?? true }
    private var sharesLocation: Bool { UserDefaults.standard.object(forKey: "com.lifeloop.family.locationSharingEnabled") as? Bool ?? true }

    func pauseCloudSubscriptions() {
        activeCheckInSequence?.cancel()
        activeCheckInSequence = nil
        checkInSubscriptionTask?.cancel()
        checkInSubscriptionTask = nil
        activeAlertSequence?.cancel()
        activeAlertSequence = nil
        alertSubscriptionTask?.cancel()
        alertSubscriptionTask = nil
    }

    func stopSharing() {
        pauseCloudSubscriptions()
        linkedDeviceIDs = []
        UserDefaults.standard.set([], forKey: linkedKey)
        groupCode = ""
    }

    func toggleLink(for device: KnownDevice) {
        if linkedDeviceIDs.contains(device.id) {
            removeDevice(deviceID: device.id)
        } else {
            removedDeviceIDs.remove(device.id)
            UserDefaults.standard.set(Array(removedDeviceIDs), forKey: removedKey)
            linkedDeviceIDs.insert(device.id)
            UserDefaults.standard.set(Array(linkedDeviceIDs), forKey: linkedKey)
            linkedDeviceKeys = linkedDeviceKeys.filter { !$0.contains(":\(device.id):") }
        }
    }

    func removeDevice(deviceID: String) {
        linkedDeviceIDs.remove(deviceID)
        UserDefaults.standard.set(Array(linkedDeviceIDs), forKey: linkedKey)
        removedDeviceIDs.insert(deviceID)
        UserDefaults.standard.set(Array(removedDeviceIDs), forKey: removedKey)
        connectedInSession.remove(deviceID)
        familyDevices.removeAll { $0.id == deviceID }
        addressCache.removeValue(forKey: deviceID)
        lastLocations.removeValue(forKey: deviceID)
        lastUploads.removeValue(forKey: deviceID)
        lastUploadedStates.removeValue(forKey: deviceID)
        lastUploadedBPMs.removeValue(forKey: deviceID)
        linkedDeviceKeys = linkedDeviceKeys.filter { !$0.contains(":\(deviceID):") }
        
        guard hasGroup else { return }
        let code = groupCode
        Task {
            do {
                let payload = FamilyTelemetryPayload(
                    groupCode: code,
                    deviceID: deviceID,
                    displayName: "[REMOVED]",
                    bpm: 0,
                    state: 0,
                    latitude: 0,
                    longitude: 0,
                    isLocationShared: false,
                    isOnline: false,
                    lastUpdated: Date()
                )
                try await apiClient.uploadTelemetry(payload)
            } catch {
                print("Failed to notify cloud of removed device: \(error)")
            }
        }
    }

    func uploadLocalDevices(_ devices: [KnownDevice], statuses: [String: DeviceStatus], fallbackLatitude: Double, fallbackLongitude: Double) {
        guard hasGroup, isSignedIn, sharesInformation else { return }
        for device in devices where linkedDeviceIDs.contains(device.id) {
            let status = statuses[device.id]
            let online = status?.isConnected == true
            let existingSnapshot = familyDevices.first(where: { $0.id == device.id })
            if online {
                connectedInSession.insert(device.id)
            } else {
                let wasConnected = connectedInSession.remove(device.id) != nil
                let cloudThinksOnline = existingSnapshot?.isOnline == true
                guard wasConnected || cloudThinksOnline else { continue }
            }
            let rawState = online ? (status?.lifeLoopState.state ?? 0) : 0
            let isCharging = online && (status?.lifeLoopState.isCharging == true)
            let currentState = effectiveUploadState(for: device.id, online: online, rawState: rawState, isCharging: isCharging)
            let currentBPM: Float = online ? (status?.lifeLoopState.bpm ?? 0) : 0
            let stateChanged = lastUploadedStates[device.id] != currentState
            let bpmChanged = lastUploadedBPMs[device.id].map { abs(currentBPM - $0) >= 1.0 } ?? true
            let onlineChanged = existingSnapshot?.isOnline != online
            guard !uploading.contains(device.id),
                  stateChanged || bpmChanged || onlineChanged || Date().timeIntervalSince(lastUploads[device.id] ?? .distantPast) > 4 else { continue }
            uploading.insert(device.id)
            let code = groupCode
            Task {
                defer { uploading.remove(device.id); lastUploads[device.id] = Date() }
                do {
                    let linkKey = "\(code):\(device.id):\(device.name)"
                    if !linkedDeviceKeys.contains(linkKey) {
                        try await apiClient.linkDevice(LinkDevicePayload(groupCode: code, deviceID: device.id, displayName: device.name))
                        linkedDeviceKeys.insert(linkKey)
                    }
                    guard hasGroup, sharesInformation, linkedDeviceIDs.contains(device.id) else { return }
                    let latestStatus = statuses[device.id]
                    let state = latestStatus?.lifeLoopState
                    let hasDeviceLocation = state.map { $0.latitude != 0 || $0.longitude != 0 } ?? false
                    let isCurrentlyOnline = latestStatus?.isConnected == true
                    let rawLatitude = hasDeviceLocation ? state?.latitude ?? 0 : fallbackLatitude
                    let rawLongitude = hasDeviceLocation ? state?.longitude ?? 0 : fallbackLongitude
                    let latitude = rawLatitude != 0 ? rawLatitude : (existingSnapshot?.latitude ?? 0)
                    let longitude = rawLongitude != 0 ? rawLongitude : (existingSnapshot?.longitude ?? 0)
                    let hasValidLocation = sharesLocation && (latitude != 0 || longitude != 0)
                    let latestRawState = isCurrentlyOnline ? (state?.state ?? 0) : 0
                    let isCurrentlyCharging = isCurrentlyOnline && (state?.isCharging == true)
                    let currentDeviceState = effectiveUploadState(for: device.id, online: isCurrentlyOnline, rawState: latestRawState, isCharging: isCurrentlyCharging)
                    let liveBPM: Float = isCurrentlyOnline ? (state?.bpm ?? 0) : 0
                    let payload = FamilyTelemetryPayload(
                        groupCode: code,
                        deviceID: device.id,
                        displayName: device.name,
                        bpm: liveBPM,
                        state: currentDeviceState,
                        latitude: hasValidLocation ? latitude : 0,
                        longitude: hasValidLocation ? longitude : 0,
                        isLocationShared: hasValidLocation,
                        isOnline: isCurrentlyOnline,
                        lastUpdated: latestStatus?.lastUpdated ?? Date()
                    )
                    try await apiClient.uploadTelemetry(payload)
                    lastUploadedStates[device.id] = currentDeviceState
                    lastUploadedBPMs[device.id] = liveBPM
                } catch { syncStatus = error.localizedDescription }
            }
        }
    }

    private func effectiveUploadState(for deviceID: String, online: Bool, rawState: Int, isCharging: Bool) -> Int {
        let pendingPingWindow = Date().timeIntervalSince(pendingCheckInSentAt[deviceID] ?? .distantPast) < 8
        if online && rawState == 0 && activeCheckIns[deviceID]?.status == "PENDING" && pendingPingWindow {
            return 5
        }
        if isCharging && (rawState == 0 || rawState == 6) {
            return 7
        }
        return rawState
    }

    func refreshFamilyDevices(force: Bool = true) async {
        guard hasGroup, isSignedIn, !isSyncing else { return }
        ensureCheckInSubscription()
        ensureAlertSubscription()
        if !force && Date().timeIntervalSince(lastRefresh ?? .distantPast) < 3 { return }
        isSyncing = true
        defer { isSyncing = false; lastRefresh = Date() }
        do {
            var fetchedDevices = try await apiClient.fetchFamilyDevices(groupCode: groupCode)
                .filter { !removedDeviceIDs.contains($0.id) && $0.state != -1 && $0.displayName != "[REMOVED]" }
            var checkInsChanged = false
            for index in fetchedDevices.indices {
                let device = fetchedDevices[index]
                if device.state == 5 {
                    observedHardwarePingDevices.insert(device.id)
                    if activeCheckIns[device.id]?.status != "PENDING" {
                        activeCheckIns[device.id] = CloudCheckIn(
                            checkInID: activeCheckIns[device.id]?.checkInID ?? UUID().uuidString,
                            groupCode: groupCode,
                            targetDeviceID: device.id,
                            initiatorName: activeCheckIns[device.id]?.initiatorName ?? "Family member",
                            status: "PENDING",
                            createdAt: activeCheckIns[device.id]?.createdAt ?? ISO8601DateFormatter().string(from: Date()),
                            resolvedAt: nil
                        )
                        checkInsChanged = true
                    }
                } else if let checkIn = activeCheckIns[device.id], checkIn.status == "PENDING" {
                    let pastInitialSyncWindow = Date().timeIntervalSince(pendingCheckInSentAt[device.id] ?? .distantPast) >= 12
                    if (observedHardwarePingDevices.contains(device.id) || pastInitialSyncWindow) && (device.state == 0 || device.state == 7) {
                        observedHardwarePingDevices.remove(device.id)
                        pendingCheckInSentAt.removeValue(forKey: device.id)
                        activeCheckIns[device.id] = CloudCheckIn(
                            checkInID: checkIn.checkInID,
                            groupCode: checkIn.groupCode,
                            targetDeviceID: checkIn.targetDeviceID,
                            initiatorName: checkIn.initiatorName,
                            status: "SAFE",
                            createdAt: checkIn.createdAt,
                            resolvedAt: ISO8601DateFormatter().string(from: Date())
                        )
                        LoopNotifications.shared.clearUnansweredCheckInReminder(deviceID: device.id)
                        checkInsChanged = true
                    } else if device.state == 0 {
                        // Keep state 5 reflected locally while the pending check-in awaits hardware/cloud sync
                        fetchedDevices[index].state = 5
                    }
                }
            }
            if checkInsChanged {
                persistActiveCheckIns()
            }
            familyDevices = fetchedDevices
            alerts = try await apiClient.alerts(code: groupCode)
            if let current = activeAlert, let updated = alerts.first(where: { $0.id == current.id }) {
                activeAlert = updated
                persistActiveAlert()
            }
            LoopNotifications.shared.receive(alerts)
            LoopNotifications.shared.notifyRemoteChargingDevicesIfNeeded(fetchedDevices, localDeviceIDs: linkedDeviceIDs)
            if let pending = activeCheckIns.values.first(where: { $0.status == "PENDING" }) {
                syncStatus = "Check-in pending (requested by \(pending.initiatorName)) — waiting for response..."
            } else {
                syncStatus = "Updated " + Date().formatted(date: .omitted, time: .shortened)
            }
            for device in familyDevices { resolveAddress(for: device) }
        } catch { syncStatus = error.localizedDescription }
    }

    func resolveAddress(for device: FamilyDeviceSnapshot) {
        guard device.isLocationShared, device.latitude != 0 || device.longitude != 0 else {
            addressCache.removeValue(forKey: device.id)
            return
        }
        let location = CLLocation(latitude: device.latitude, longitude: device.longitude)
        if let previous = lastLocations[device.id],
           let cached = addressCache[device.id],
           !cached.isEmpty,
           location.distance(from: previous) < 50 {
            return
        }
        if let lastAttempt = lastGeocodeAttempts[device.id],
           Date().timeIntervalSince(lastAttempt) < 60 {
            return
        }
        guard !geocodingIDs.contains(device.id) else { return }
        geocodingIDs.insert(device.id)
        lastGeocodeAttempts[device.id] = Date()
        Task {
            defer { geocodingIDs.remove(device.id) }
            let geocoder = CLGeocoder()
            guard let placemark = try? await geocoder.reverseGeocodeLocation(location).first else { return }
            let streetParts = [placemark.subThoroughfare, placemark.thoroughfare].compactMap { $0 }.filter { !$0.isEmpty }
            let streetLine = streetParts.isEmpty ? (placemark.name ?? "") : streetParts.joined(separator: " ")
            let cityState = [placemark.locality, placemark.administrativeArea].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
            let cityStateZip = [cityState, placemark.postalCode].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            let formatted = [streetLine, cityStateZip].filter { !$0.isEmpty }.joined(separator: ", ")
            if !formatted.isEmpty {
                addressCache[device.id] = formatted
                lastLocations[device.id] = location
            }
        }
    }

    /// Called at countdown start. AWS owns the grace period, and alertID stays stable on retry.
    @discardableResult
    func sendMyEmergencyAlert(deviceID: String?, displayName: String, latitude: Double, longitude: Double, reason: String) async -> Bool {
        guard hasGroup else { return false }
        emergencyError = nil
        let input = pendingInput ?? StartEmergencyInput(alertID: UUID().uuidString, groupCode: groupCode, deviceID: deviceID, displayName: displayName, latitude: sharesLocation ? latitude : 0, longitude: sharesLocation ? longitude : 0, reason: reason)
        pendingInput = input
        do {
            activeAlert = try await apiClient.startEmergency(input)
            persistActiveAlert()
            syncStatus = "Family alert created"
            return true
        } catch {
            pendingInput = nil
            emergencyError = error.localizedDescription
            syncStatus = "Alert delivery unconfirmed: " + error.localizedDescription
            // Do not replay a stale SOS automatically later.
            return false
        }
    }

    func beginEmergencySession() {
        activeAlert = nil
        persistActiveAlert()
        pendingInput = nil
        emergencyError = nil
    }

    func cancelMyOwnEmergency(deviceID: String?, displayName: String) async {
        guard let id = pendingInput?.alertID ?? activeAlert?.alertID else {
            emergencyError = nil
            return
        }
        let existingStatus = (activeAlert?.id == id ? activeAlert?.status : nil)
            ?? alerts.first(where: { $0.id == id })?.status
        if existingStatus == "CANCELED" || existingStatus == "DISPATCHED" {
            pendingInput = nil
            emergencyError = nil
            syncStatus = existingStatus == "CANCELED" ? "Alert canceled before calls" : "Call workflow already started"
            return
        }
        do {
            let canceled = try await apiClient.cancelEmergency(alertID: id)
            guard canceled.status == "CANCELED" else {
                emergencyError = "The service has not confirmed cancellation. Calls may already have started."
                return
            }
            activeAlert = canceled
            persistActiveAlert()
            pendingInput = nil
            emergencyError = nil
            syncStatus = "Alert canceled before calls"
        } catch {
            if await reconcileTerminalAlertStatus(alertID: id, error: error, isOwnEmergency: true) {
                return
            }
            emergencyError = error.localizedDescription
            syncStatus = "Cancellation not confirmed: " + error.localizedDescription
        }
    }

    func cancelAlert(_ alert: CloudAlert) async {
        guard alert.status == "PENDING" else {
            syncStatus = alert.status == "CANCELED" ? "Alert already canceled" : "Call workflow already started"
            return
        }
        do {
            let updated = try await apiClient.cancelEmergency(alertID: alert.id)
            alerts = alerts.map { $0.id == updated.id ? updated : $0 }
            if activeAlert?.id == updated.id {
                activeAlert = updated
                persistActiveAlert()
                if updated.status == "CANCELED" || updated.status == "DISPATCHED" {
                    pendingInput = nil
                    emergencyError = nil
                }
            }
            syncStatus = "Alert canceled"
            LoopNotifications.shared.receive([updated])
        } catch {
            if await reconcileTerminalAlertStatus(alertID: alert.id, error: error, isOwnEmergency: false) {
                return
            }
            syncStatus = "Cancellation not confirmed: " + error.localizedDescription
        }
    }

    private func reconcileTerminalAlertStatus(alertID: String, error: Error, isOwnEmergency: Bool) async -> Bool {
        if let latestAlerts = try? await apiClient.alerts(code: groupCode) {
            alerts = latestAlerts
            if let remoteAlert = latestAlerts.first(where: { $0.id == alertID }) {
                if activeAlert?.id == remoteAlert.id || (isOwnEmergency && pendingInput?.alertID == remoteAlert.id) {
                    activeAlert = remoteAlert
                    persistActiveAlert()
                }
                if remoteAlert.status == "CANCELED" || remoteAlert.status == "DISPATCHED" {
                    if isOwnEmergency || activeAlert?.id == remoteAlert.id {
                        pendingInput = nil
                        emergencyError = nil
                    }
                    syncStatus = remoteAlert.status == "CANCELED" ? "Alert canceled before calls" : "Call workflow already started"
                    if !isOwnEmergency {
                        LoopNotifications.shared.receive([remoteAlert])
                    }
                    return true
                }
            }
        }
        if error.localizedDescription.localizedCaseInsensitiveContains("already canceled") {
            if isOwnEmergency {
                pendingInput = nil
                emergencyError = nil
            }
            syncStatus = "Alert already canceled"
            return true
        }
        return false
    }

    func cancelEmergency(for device: FamilyDeviceSnapshot) async {
        for alert in alerts where alert.deviceID == device.id && alert.status == "PENDING" {
            await cancelAlert(alert)
        }
    }

    private func persistActiveAlert() {
        UserDefaults.standard.set(try? JSONEncoder().encode(activeAlert), forKey: "emergency.active." + groupCode)
    }

    private func persistActiveCheckIns() {
        UserDefaults.standard.set(try? JSONEncoder().encode(activeCheckIns), forKey: checkInsKey)
    }

    func ensureCheckInSubscription() {
        guard hasGroup, isSignedIn, checkInSubscriptionTask == nil else { return }
        let code = groupCode
        checkInSubscriptionTask = Task { [weak self] in
            var backoffSeconds = 2
            while !Task.isCancelled {
                guard let self, self.hasGroup, self.isSignedIn else { break }
                let sequence = self.apiClient.subscribeToCheckIns(code: code)
                self.activeCheckInSequence = sequence
                do {
                    for try await event in sequence {
                        if Task.isCancelled { break }
                        switch event {
                        case .connection(let state):
                            if state == .connected {
                                backoffSeconds = 2
                            } else if state == .disconnected {
                                break
                            }
                        case .data(let result):
                            if case .success(let checkIn) = result {
                                self.handleCheckInUpdate(checkIn)
                            }
                        }
                    }
                } catch {
                    if Task.isCancelled { break }
                    if error.localizedDescription.localizedCaseInsensitiveContains("unauthorized") {
                        backoffSeconds = min(backoffSeconds * 2, 30)
                    }
                }
                sequence.cancel()
                self.activeCheckInSequence = nil
                try? await Task.sleep(for: .seconds(backoffSeconds))
            }
            await MainActor.run { [weak self] in
                self?.activeCheckInSequence?.cancel()
                self?.activeCheckInSequence = nil
                self?.checkInSubscriptionTask = nil
            }
        }
    }

    private func handleCheckInUpdate(_ checkIn: CloudCheckIn) {
        activeCheckIns[checkIn.targetDeviceID] = checkIn
        persistActiveCheckIns()
        if checkIn.status == "PENDING" {
            pendingCheckInSentAt[checkIn.targetDeviceID] = Date()
            if let index = familyDevices.firstIndex(where: { $0.id == checkIn.targetDeviceID }), familyDevices[index].state == 0 {
                familyDevices[index].state = 5
            }
            syncStatus = "Check-in requested by \(checkIn.initiatorName)"
            if !handledCheckInIDs.contains(checkIn.checkInID) {
                handledCheckInIDs.insert(checkIn.checkInID)
                incomingPing = checkIn
                if linkedDeviceIDs.contains(where: { $0.caseInsensitiveCompare(checkIn.targetDeviceID) == .orderedSame }) {
                    LoopNotifications.shared.postIncomingCheckInNotification(
                        checkInID: checkIn.checkInID,
                        requester: checkIn.initiatorName,
                        groupCode: checkIn.groupCode
                    )
                }
                NotificationCenter.default.post(
                    name: .lifeLoopIncomingPing,
                    object: nil,
                    userInfo: ["targetDeviceID": checkIn.targetDeviceID]
                )
            }
        } else if checkIn.status == "SAFE" {
            pendingCheckInSentAt.removeValue(forKey: checkIn.targetDeviceID)
            observedHardwarePingDevices.remove(checkIn.targetDeviceID)
            LoopNotifications.shared.clearUnansweredCheckInReminder(deviceID: checkIn.targetDeviceID)
            LoopNotifications.shared.clearIncomingCheckInNotification(checkInID: checkIn.checkInID)
            if let index = familyDevices.firstIndex(where: { $0.id == checkIn.targetDeviceID }), familyDevices[index].state == 5 {
                familyDevices[index].state = 0
            }
            syncStatus = "Check-in confirmed SAFE!"
        }
    }

    func ensureAlertSubscription() {
        guard hasGroup, isSignedIn, alertSubscriptionTask == nil else { return }
        let code = groupCode
        alertSubscriptionTask = Task { [weak self] in
            var backoffSeconds = 2
            while !Task.isCancelled {
                guard let self, self.hasGroup, self.isSignedIn else { break }
                let sequence = self.apiClient.subscribeToAlerts(code: code)
                self.activeAlertSequence = sequence
                do {
                    for try await event in sequence {
                        if Task.isCancelled { break }
                        switch event {
                        case .connection(let state):
                            if state == .connected {
                                backoffSeconds = 2
                            } else if state == .disconnected {
                                break
                            }
                        case .data(let result):
                            if case .success(let alert) = result {
                                self.handleAlertUpdate(alert)
                            }
                        }
                    }
                } catch {
                    if Task.isCancelled { break }
                    if error.localizedDescription.localizedCaseInsensitiveContains("unauthorized") {
                        backoffSeconds = min(backoffSeconds * 2, 30)
                    }
                }
                sequence.cancel()
                self.activeAlertSequence = nil
                try? await Task.sleep(for: .seconds(backoffSeconds))
            }
            await MainActor.run { [weak self] in
                self?.activeAlertSequence?.cancel()
                self?.activeAlertSequence = nil
                self?.alertSubscriptionTask = nil
            }
        }
    }

    private func handleAlertUpdate(_ alert: CloudAlert) {
        if let index = alerts.firstIndex(where: { $0.id == alert.id }) {
            alerts[index] = alert
        } else {
            alerts.insert(alert, at: 0)
        }
        let isCurrentSession = activeAlert?.id == alert.id || pendingInput?.alertID == alert.id
        if isCurrentSession || (activeAlert == nil && alert.status == "PENDING") {
            activeAlert = alert
            persistActiveAlert()
        }
        if isCurrentSession && (alert.status == "CANCELED" || alert.status == "DISPATCHED") {
            pendingInput = nil
            emergencyError = nil
        }
        LoopNotifications.shared.receive([alert])
    }

    func clearResolvedCheckIn(for deviceID: String) {
        guard activeCheckIns[deviceID]?.status == "SAFE" else { return }
        activeCheckIns.removeValue(forKey: deviceID)
        persistActiveCheckIns()
    }

    func requestCheckIn(for deviceID: String) async {
        ensureCheckInSubscription()
        syncStatus = "Sending check-in request..."
        do {
            let checkIn = try await apiClient.sendPing(code: groupCode, targetDeviceID: deviceID)
            activeCheckIns[deviceID] = checkIn
            pendingCheckInSentAt[deviceID] = Date()
            persistActiveCheckIns()
            let targetMember = familyDevices.first(where: { $0.id == deviceID })
            let wearerName = (targetMember?.ownerName.isEmpty == false ? targetMember?.ownerName : targetMember?.displayName) ?? "Your family member"
            LoopNotifications.shared.scheduleUnansweredCheckInReminder(deviceID: deviceID, wearerName: wearerName, groupCode: groupCode)
            if let index = familyDevices.firstIndex(where: { $0.id == deviceID }), familyDevices[index].state == 0 {
                familyDevices[index].state = 5
            }
            syncStatus = "Check-in ping sent! Waiting for response..."
            if !handledCheckInIDs.contains(checkIn.checkInID) {
                handledCheckInIDs.insert(checkIn.checkInID)
                incomingPing = checkIn
                NotificationCenter.default.post(
                    name: .lifeLoopIncomingPing,
                    object: nil,
                    userInfo: ["targetDeviceID": checkIn.targetDeviceID]
                )
            }
        } catch {
            syncStatus = "Ping failed: \(error.localizedDescription)"
        }
    }

    func acknowledgeCheckInIfNeeded(for deviceID: String) async {
        guard let checkIn = activeCheckIns[deviceID], checkIn.status == "PENDING" else { return }
        do {
            let updated = try await apiClient.acknowledgePing(checkInID: checkIn.checkInID)
            activeCheckIns[deviceID] = updated
            pendingCheckInSentAt.removeValue(forKey: deviceID)
            observedHardwarePingDevices.remove(deviceID)
            LoopNotifications.shared.clearUnansweredCheckInReminder(deviceID: deviceID)
            LoopNotifications.shared.clearIncomingCheckInNotification(checkInID: checkIn.checkInID)
            persistActiveCheckIns()
            if let index = familyDevices.firstIndex(where: { $0.id == deviceID }), familyDevices[index].state == 5 {
                familyDevices[index].state = 0
            }
            lastUploads[deviceID] = .distantPast
            syncStatus = "Check-in confirmed SAFE!"
        } catch {
            syncStatus = "Acknowledge failed: \(error.localizedDescription)"
        }
    }
}
