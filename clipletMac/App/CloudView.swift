import ClipletUI
import SwiftUI

/// The cloud tab of the settings: connect a Supabase project, or the state of the connected one.
struct CloudView: View {
    let model: HistoryModel
    let cloud: CloudModel
    let capture: ClipboardCapture

    var body: some View {
        CloudForm(model: model, cloud: cloud, copySetupSQL: copySetupSQL)
            .banner(model.banner)
    }

    /// The same file as the Linux app's, put in the app when it is built.
    private func copySetupSQL() {
        do {
            guard let url = Bundle.main.url(forResource: "setup", withExtension: "sql") else { throw CocoaError(.fileNoSuchFile) }
            capture.put(try String(contentsOf: url, encoding: .utf8))
            model.flash("Copied. Run it in Supabase's SQL Editor.")
        } catch {
            model.flash(error.localizedDescription)
        }
    }
}
