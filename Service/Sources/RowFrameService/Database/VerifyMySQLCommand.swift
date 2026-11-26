import Vapor

struct VerifyMySQLCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    let help = "Read the approved MySQL fixture using verified TLS and print exact values as JSON."

    func run(using context: CommandContext, signature: Signature) async throws {
        let application = context.application
        let database = try MySQLFixtureDatabase()
        let reading = try await database.verify(on: application.eventLoopGroup.next(), logger: application.logger)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(reading), as: UTF8.self))
    }
}
