import FoveoKit

if CommandLine.arguments.dropFirst() == ["--mcp-stdio"] {
    try await FoveoApp.serveDesktop()
} else {
    FoveoApp.run()
}
