import SwiftUI

struct ParentView: View {
    @Environment(AppModel.self) private var model
    var showDevices: () -> Void = {}
    var showActivity: () -> Void = {}
    @State private var showMonitoringError = false

    var body: some View {
        NightstandView(role: .parent, showDevices: showDevices, showActivity: showActivity)
            .onAppear {
                showMonitoringError = model.monitoringControlError != nil
            }
            .task { await model.refreshParent() }
            .onChange(of: model.monitoringControlError) { _, failure in
                showMonitoringError = failure != nil
            }
            .alert("Monitoring not confirmed", isPresented: $showMonitoringError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(model.monitoringControlError ?? "Check the nursery phone before relying on monitoring.")
            }
            // Its own alert: the status refresh that confirms the earlier Pause clears a monitoring error.
            .alert("Monitoring is still off", isPresented: Binding(get: { model.resumeOnUnlockLapsed }, set: { if !$0 { model.dismissResumeOnUnlockLapse() } })) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("The nursery iPhone wasn’t unlocked within the hour, so monitoring did not resume. Unlock it, or start monitoring again.")
            }
    }
}
