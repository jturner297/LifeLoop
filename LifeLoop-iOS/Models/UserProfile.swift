import Foundation
import Observation
import Amplify

enum AppRole: String, Codable, CaseIterable {
    case wearer = "wearer"
    case family = "family"

    var title: String {
        switch self {
        case .wearer: return "Wearable Wearer"
        case .family: return "Caretaker / Family"
        }
    }

    var subtitle: String {
        switch self {
        case .wearer: return "Simple screen for checking battery, turning wearable on/off, and canceling alerts."
        case .family: return "Full dashboard for monitoring family devices, maps, and emergency contacts."
        }
    }
}

struct LoopGroup: Identifiable, Codable, Equatable {
    var id: String
    var name: String
}

struct GroupContactDraft: Codable {
    let groupCode: String
    let ownerName: String
    let phone: String
    let email: String
    let consent: Bool
}

/// Contact drafts are intentionally local only. No API client accepts this type.
@MainActor @Observable
final class UserProfile {
    var name: String { didSet { save() } }
    var birthday: Date? { didSet { save() } }
    var phone: String { didSet { save() } }
    var email: String { didSet { save() } }
    var contactConsent: Bool { didSet { save() } }
    var groups: [LoopGroup] { didSet { save() } }
    var accountRole: AppRole { didSet { saveRole() } }
    private(set) var memberships: [CloudMember] = []
    private(set) var isSignedIn = false
    private(set) var currentUserID: String?
    private(set) var cloudStatus = "Sign in to load your families."
    private var lastCloudRefresh: Date?
    private(set) var managers: [String: FamilyDeviceManager] = [:]

    init() {
        let defaults = UserDefaults.standard
        name = defaults.string(forKey: "profile.name") ?? ""
        birthday = defaults.object(forKey: "profile.birthday") as? Date
        phone = defaults.string(forKey: "profile.phone") ?? ""
        email = defaults.string(forKey: "profile.email") ?? ""
        contactConsent = defaults.bool(forKey: "profile.contactConsent")
        accountRole = AppRole(rawValue: defaults.string(forKey: "userRole") ?? "") ?? .family
        let cachedGroups = defaults.data(forKey: "profile.groups")
            .flatMap { try? JSONDecoder().decode([LoopGroup].self, from: $0) } ?? []
        if cachedGroups.isEmpty, let legacy = defaults.string(forKey: "com.lifeloop.family.groupCode"), !legacy.isEmpty {
            groups = [LoopGroup(id: legacy, name: "My group")]
        } else {
            groups = cachedGroups
        }
        for group in groups {
            managers[group.id] = FamilyDeviceManager(groupCode: group.id)
        }
    }

    var contactDrafts: [GroupContactDraft] {
        groups.map { GroupContactDraft(groupCode: $0.id, ownerName: name, phone: phone, email: email, consent: contactConsent) }
    }

    func refreshFamilies(force: Bool = true) async {
        if !force && Date().timeIntervalSince(lastCloudRefresh ?? .distantPast) < 30 { return }
        lastCloudRefresh = Date()
        do {
            let session = try await Amplify.Auth.fetchAuthSession()
            isSignedIn = session.isSignedIn
            UserDefaults.standard.set(session.isSignedIn, forKey: "cloud.isSignedIn")
            guard session.isSignedIn else {
                for manager in managers.values {
                    manager.pauseCloudSubscriptions()
                }
                memberships = []
                groups = []
                managers = [:]
                currentUserID = nil
                cloudStatus = "Sign in to create or join a family."
                return
            }
            let user = try await Amplify.Auth.getCurrentUser()
            let userChanged = UserDefaults.standard.string(forKey: "cloud.lastUserID") != user.userId
            if userChanged {
                for manager in managers.values {
                    manager.pauseCloudSubscriptions()
                }
                managers = [:]
                LoopNotifications.shared.resetForAccountChange()
            }
            currentUserID = user.userId
            UserDefaults.standard.set(user.userId, forKey: "cloud.lastUserID")
            await resolveAccountRole(for: user.userId, username: user.username)
            let fetched = try await FamilyAPIClient.shared.myFamilies()
            memberships = fetched
            if userChanged {
                let nameMap = UserDefaults.standard.dictionary(forKey: "account.namesByUserID") as? [String: String] ?? [:]
                if let savedName = nameMap[user.userId], !savedName.isEmpty {
                    name = savedName
                } else if let cloudName = fetched.first(where: { !$0.displayName.isEmpty })?.displayName {
                    name = cloudName
                } else {
                    name = ""
                }
            }
            let savedNames = UserDefaults.standard.dictionary(forKey: "group.nicknames") as? [String: String] ?? [:]
            groups = fetched.map { LoopGroup(id: $0.groupCode, name: savedNames[$0.groupCode] ?? "Family " + $0.groupCode) }
            let codes = Set(groups.map(\.id))
            for (code, manager) in managers where !codes.contains(code) {
                manager.pauseCloudSubscriptions()
            }
            managers = managers.filter { codes.contains($0.key) }
            for group in groups where managers[group.id] == nil {
                managers[group.id] = FamilyDeviceManager(groupCode: group.id)
            }
            for manager in managers.values {
                manager.ensureCheckInSubscription()
                manager.ensureAlertSubscription()
            }
            cloudStatus = "Families are up to date."
        } catch { cloudStatus = error.localizedDescription }
    }

    func createGroup(nickname: String) async throws {
        let family = try await FamilyAPIClient.shared.createFamily(displayName: name)
        saveNickname(nickname, code: family.groupCode)
        await refreshFamilies()
    }

    func joinGroup(nickname: String, code: String) async throws {
        let family = try await FamilyAPIClient.shared.joinFamily(code: code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), displayName: name)
        saveNickname(nickname, code: family.groupCode)
        await refreshFamilies()
    }

    func leaveGroup(_ group: LoopGroup) async throws {
        try await FamilyAPIClient.shared.membershipAction("leaveFamily", code: group.id)
        managers[group.id]?.stopSharing()
        managers.removeValue(forKey: group.id)
        await refreshFamilies()
    }

    func role(in code: String) -> FamilyRole? {
        memberships.first { $0.groupCode == code }?.role
    }

    func renameGroup(_ group: LoopGroup, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        saveNickname(trimmed, code: group.id)
        groups[index].name = trimmed
    }

    private func saveNickname(_ name: String, code: String) {
        var names = UserDefaults.standard.dictionary(forKey: "group.nicknames") as? [String: String] ?? [:]
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { names[code] = trimmed }
        UserDefaults.standard.set(names, forKey: "group.nicknames")
    }

    private func save() {
        let defaults = UserDefaults.standard
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(trimmedName, forKey: "profile.name")
        if let userID = currentUserID, !trimmedName.isEmpty {
            var nameMap = defaults.dictionary(forKey: "account.namesByUserID") as? [String: String] ?? [:]
            nameMap[userID] = trimmedName
            defaults.set(nameMap, forKey: "account.namesByUserID")
        }
        defaults.set(birthday, forKey: "profile.birthday")
        if let birthday {
            defaults.set(Calendar.current.dateComponents([.year], from: birthday, to: Date()).year ?? 0, forKey: "userAge")
        } else {
            defaults.set(0, forKey: "userAge")
        }
        defaults.set(phone, forKey: "profile.phone")
        defaults.set(email, forKey: "profile.email")
        defaults.set(contactConsent, forKey: "profile.contactConsent")
        defaults.set(try? JSONEncoder().encode(groups), forKey: "profile.groups")
        defaults.set(try? JSONEncoder().encode(contactDrafts), forKey: "profile.contactDrafts")
    }

    func setPendingSignUpRole(_ role: AppRole, for email: String) {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var map = UserDefaults.standard.dictionary(forKey: "account.rolesByEmail") as? [String: String] ?? [:]
        map[normalized] = role.rawValue
        UserDefaults.standard.set(map, forKey: "account.rolesByEmail")
        accountRole = role
    }

    private func saveRole() {
        let defaults = UserDefaults.standard
        defaults.set(accountRole.rawValue, forKey: "userRole")
        if let userID = currentUserID {
            var idMap = defaults.dictionary(forKey: "account.rolesByUserID") as? [String: String] ?? [:]
            idMap[userID] = accountRole.rawValue
            defaults.set(idMap, forKey: "account.rolesByUserID")
        }
    }

    private func resolveAccountRole(for userID: String, username: String) async {
        let defaults = UserDefaults.standard
        var emailAttr = username.lowercased()
        if let attributes = try? await Amplify.Auth.fetchUserAttributes() {
            if let foundEmail = attributes.first(where: { $0.key == .email })?.value.lowercased() {
                emailAttr = foundEmail
            }
            if let profileAttr = attributes.first(where: { $0.key == .profile })?.value,
               let cognitoRole = AppRole(rawValue: profileAttr.lowercased()) {
                accountRole = cognitoRole
                return
            }
        }
        let idMap = defaults.dictionary(forKey: "account.rolesByUserID") as? [String: String] ?? [:]
        if let savedRoleStr = idMap[userID], let savedRole = AppRole(rawValue: savedRoleStr) {
            accountRole = savedRole
            return
        }
        let emailMap = defaults.dictionary(forKey: "account.rolesByEmail") as? [String: String] ?? [:]
        if let savedEmailRoleStr = emailMap[emailAttr], let savedEmailRole = AppRole(rawValue: savedEmailRoleStr) {
            accountRole = savedEmailRole
            _ = try? await Amplify.Auth.update(userAttribute: AuthUserAttribute(.profile, value: savedEmailRole.rawValue))
            return
        }
        if emailAttr.contains("wearer") {
            accountRole = .wearer
        } else {
            accountRole = .family
        }
    }
}
