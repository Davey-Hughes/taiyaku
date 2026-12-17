import AppUI
import SwiftUI

@main
struct TaiyakuApp: App {
    @UIApplicationDelegateAdaptor(TaiyakuAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    private let dependencies = AppDependencies.shared

    var body: some Scene {
        WindowGroup {
            Group {
                if let environment = dependencies.environment {
                    RootNavigationView(environment: environment)
                } else {
                    StartupErrorView(
                        message: dependencies.startupError
                            ?? "Unable to open the local Taiyaku database.",
                        onRetry: {
                            dependencies.retryInitialization()
                        }
                    )
                }
            }
            .onOpenURL { url in
                dependencies.handleIncomingURL(url)
            }
            .onChange(of: scenePhase, initial: true) { _, newPhase in
                switch newPhase {
                case .active:
                    dependencies.handleSceneDidBecomeActive()
                case .background:
                    dependencies.environment?.didEnterBackground()
                default:
                    break
                }
            }
        }
    }
}

/// Fallback view displayed if the on-disk SQLite store fails to open during launch.
private struct StartupErrorView: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Storage Unavailable", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Retry", action: onRetry)
                .buttonStyle(.borderedProminent)
        }
        .padding()
    }
}
