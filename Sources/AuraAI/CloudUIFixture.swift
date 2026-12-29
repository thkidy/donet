import Foundation
import Synchronization

/// Synthetic native QA boundary, no credential storage on disk and no network implementation.
private final class FormFixtureVault: KeyVault {
    private let values = Mutex([String:String]())
    func contains(_ settings: AISettings) -> Bool {
        guard let scope=try? MacKeychain().account(settings) else { return false }
        return values.withLock { $0[scope] != nil }
    }
    func read(_ settings: AISettings) throws -> String {
        let scope=try MacKeychain().account(settings)
        guard let fixture=values.withLock({ $0[scope] }) else {throw AIError.key}
        return fixture
    }
    func save(_ key:String,for settings:AISettings) throws {
        guard ["","fixture-first","fixture-second"].contains(key) else {throw AIError.key}
        let scope=try MacKeychain().account(settings)
        values.withLock { $0[scope]=key.isEmpty ? nil : key }
    }
}
private struct FormFixtureProvider: CloudInference {
    func run(prompt:String,settings:AISettings,key:String,image:Data?,
             emit:@Sendable (String) throws -> Void) async throws -> AIUsage? {
        guard key=="fixture-second",prompt=="Ответь одним словом: привет.",image==nil else {throw AIError.response}
        try emit("Fixture OK")
        return .init(input:8,output:3,settings:settings)
    }
}
extension AIEngine {
    package static func syntheticCloudUIFixture(in directory:URL) -> AIEngine {
        AIEngine(keys:FormFixtureVault(),budget:Budget(directory:directory),cloud:FormFixtureProvider(),
                 runtime:Runtime(device:{.init()},online:{true},appleAvailable:{_ in false}))
    }
}
