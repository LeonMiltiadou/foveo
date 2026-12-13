import FoveoTransport
import Foundation

do {
    try await BridgeClient.serveDesktop()
} catch {
    FileHandle.standardError.write(Data("Open Foveo and check the local inbox.\n".utf8))
    exit(1)
}
