#if os(tvOS)
import SwiftUI

struct TVRemoteHelpView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            Label("Remote", systemImage: "appletvremote.gen1").font(.system(size: 38, weight: .semibold))
            Text("Move through Nova with the clickpad or directional buttons. Press the center to choose a title or action.")
            Label("Back: return from a title, or open or close the top-left navigation menu on a main page.", systemImage: "chevron.left")
            Label("Play/Pause: control the current video during playback.", systemImage: "playpause")
            Text("For text entry, open Apple TV Remote in your iPhone or iPad Control Center and choose this Apple TV. Both devices must be able to reach each other on your network.")
                .foregroundStyle(.white.opacity(0.72))
            Button("Done") { dismiss() }
                .padding(.top, 10)
                .buttonStyle(TVReferenceButtonStyle())
        }
        .font(.system(size: 26))
        .padding(60).frame(maxWidth: 1200, maxHeight: .infinity, alignment: .center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TVReferenceStyle.canvas.ignoresSafeArea())
        .onExitCommand { dismiss() }
    }
}
#endif
