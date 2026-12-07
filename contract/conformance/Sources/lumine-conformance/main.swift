import Darwin
import LumineConformanceCore

let exitCode = ConformanceCLI.run(arguments: Array(CommandLine.arguments.dropFirst()))
Darwin.exit(exitCode)
