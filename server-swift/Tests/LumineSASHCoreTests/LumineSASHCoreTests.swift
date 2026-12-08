// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import Testing
@testable import LumineSASHCore

@Test("Special token constants match canonical Lumine2 spec")
func canonicalTokenConstants() {
    #expect(SpecialTokens.stopIDs == [248_078, 248_046])
    #expect(SpecialTokens.actionOnlyForbiddenIDs == [248_068, 248_069, 248_080, 248_081])
}
