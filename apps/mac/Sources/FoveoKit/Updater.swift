import Combine
import Foundation
import Sparkle

@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    @Published private(set) var canCheckForUpdates = false

    private var controller: SPUStandardUpdaterController?
    private var cancellable: AnyCancellable?
    private let forceInert: Bool?
    private var inertAutoChecks = true
    private var inertAutoDownloads = false

    init(inert: Bool? = nil) {
        self.forceInert = inert
    }

    var isInert: Bool {
        forceInert ?? (AppIdentity.current.isDev || Outside.isInert)
    }

    var isActive: Bool { controller != nil }

    var automaticallyChecksForUpdates: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? inertAutoChecks }
        set {
            if let updater = controller?.updater {
                updater.automaticallyChecksForUpdates = newValue
            } else {
                inertAutoChecks = newValue
            }
            objectWillChange.send()
        }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? inertAutoDownloads }
        set {
            if let updater = controller?.updater {
                updater.automaticallyDownloadsUpdates = newValue
            } else {
                inertAutoDownloads = newValue
            }
            objectWillChange.send()
        }
    }

    func start() {
        guard controller == nil, !isInert else { return }
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              !feed.isEmpty else {
            Log.app.debug("updater.skipped reason=missing-feed-url")
            return
        }
        let standard = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        controller = standard
        canCheckForUpdates = standard.updater.canCheckForUpdates
        cancellable = standard.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] canCheck in
                self?.canCheckForUpdates = canCheck
            }
        Log.app.info("updater.started feed=\(feed, privacy: .public)")
    }

    func checkForUpdates() {
        guard Outside.allows("updater"), !isInert else { return }
        if controller == nil { start() }
        controller?.checkForUpdates(nil)
    }
}
