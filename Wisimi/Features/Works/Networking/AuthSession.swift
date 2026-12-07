import Foundation
import Observation
import Security

@Observable
@MainActor
final class AuthSession {
    private(set) var auth: AuthResponse?
    private(set) var isLoading = false
    var errorMessage: String?

    var isLoggedIn: Bool { auth?.token.isEmpty == false }
    var username: String? { auth?.user?.name }
    var token: String? { auth?.token }
    var recommenderUuid: String? { auth?.user?.recommenderUuid }

    @ObservationIgnored private let client: ASMRClient
    @ObservationIgnored private let store = KeychainItem(service: "wisimi.auth", account: "auth")

    init(client: ASMRClient) {
        self.client = client
        auth = (try? store.load()).flatMap { try? JSONDecoder().decode(AuthResponse.self, from: $0) }
    }

    func login(name: String, password: String) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let auth = try await client.login(name: name, password: password)
            try store.save(JSONEncoder().encode(auth))
            self.auth = auth
        } catch {
            errorMessage = error.userFacingMessage
        }
    }

    func logout() {
        auth = nil
        errorMessage = nil
        try? store.delete()
    }
}

struct AuthResponse: Codable {
    let user: AuthUser?
    let token: String
}

struct AuthUser: Codable {
    let loggedIn: Bool?
    let name: String?
    let group: String?
    let email: String?
    let recommenderUuid: String?
}
