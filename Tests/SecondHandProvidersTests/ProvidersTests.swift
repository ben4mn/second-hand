import Testing
@testable import SecondHandProviders

@Test func allProvidersHaveNames() {
    #expect(ProviderKind.allCases.count == 4)
    for kind in ProviderKind.allCases {
        #expect(!kind.displayName.isEmpty)
    }
}

@Test func keychainAccountsAreDistinct() {
    let accounts = Set(ProviderKind.allCases.map(\.keychainAccount))
    #expect(accounts.count == ProviderKind.allCases.count)
}
