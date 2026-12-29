import ClipletUI
import SwiftUI

/// The cloud tab of the settings: connect a Supabase project, or the state of the connected one.
struct CloudView: View {
    let model: HistoryModel
    let cloud: CloudModel
    let capture: ClipboardCapture

    var body: some View {
        CloudForm(model: model, cloud: cloud) { capture.put($0) }
    }
}
