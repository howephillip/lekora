import SwiftUI

/// More Voice Options (docs/voice.md): the voice settings used less often, opened from Chat Settings.
struct VoiceOptionsView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String

    var body: some View {
        LKPage { EmptyView() }
            .navigationTitle("Voice")
            .navigationBarTitleDisplayMode(.inline)
    }
}
