import SwiftUI
import SecondHandCore
import SecondHandProviders

struct SettingsView: View {
    var body: some View {
        TabView {
            APIKeysPane()
                .tabItem { Label("API Keys", systemImage: "key") }
        }
        .frame(width: 520, height: 320)
    }
}

struct APIKeysPane: View {
    @AppStorage("selectedProvider") private var selectedProvider: ProviderKind = .anthropic
    @State private var keyText = ""
    @State private var hasStoredKey = false
    @State private var status = ""

    private let store = KeychainStore()

    var body: some View {
        Form {
            Picker("Provider", selection: $selectedProvider) {
                ForEach(ProviderKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }

            SecureField("API key", text: $keyText, prompt: Text(hasStoredKey ? "Stored in Keychain" : "Paste your key"))

            HStack {
                Button("Save") { save() }
                    .disabled(keyText.isEmpty)
                Button("Remove", role: .destructive) { remove() }
                    .disabled(!hasStoredKey)
                Spacer()
                Text(status).foregroundStyle(.secondary).font(.footnote)
            }

            Text("Keys are kept in your macOS Keychain and sent only to the provider you pick. Model and endpoint settings come in a later phase.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onChange(of: selectedProvider) { load() }
    }

    private func load() {
        keyText = ""
        status = ""
        hasStoredKey = ((try? store.get(account: selectedProvider.keychainAccount)) ?? nil) != nil
    }

    private func save() {
        do {
            try store.set(keyText, account: selectedProvider.keychainAccount)
            keyText = ""
            hasStoredKey = true
            status = "Saved"
        } catch {
            Log.app.error("Keychain save failed: \(String(describing: error), privacy: .public)")
            status = "Save failed"
        }
    }

    private func remove() {
        do {
            try store.delete(account: selectedProvider.keychainAccount)
            hasStoredKey = false
            status = "Removed"
        } catch {
            status = "Remove failed"
        }
    }
}
