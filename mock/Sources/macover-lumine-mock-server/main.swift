// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation
import LumineMockCore

let exitCode = MockServerRunner.run(arguments: Array(CommandLine.arguments.dropFirst()))
Darwin.exit(exitCode)
