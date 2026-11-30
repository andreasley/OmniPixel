import Foundation

// The entry point only dispatches; see README.md for what each command does.

let options: Options
do {
    options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    Log.shared.warn("\(error)")
    FileHandle.standardError.write(Data("\n\(Options.usage)\n".utf8))
    exit(64)
}

do {
    switch options.command {
    case .help:
        print(Options.usage)
        exit(0)
    case .status:
        print(Status.report(options))
        exit(0)
    case .replay(let paths):
        exit(Replay.run(paths: paths, options: options))
    case .work:
        exit(try Worker(options: options).run())
    case .run:
        exit(try Supervisor(options: options).run())
    }
} catch {
    Log.shared.warn("\(error)")
    exit(1)
}
