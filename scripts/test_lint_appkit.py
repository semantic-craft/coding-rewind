# SPDX-License-Identifier: MIT
import unittest

import lint_invariants as lint


class AppKitGuardTests(unittest.TestCase):
    def test_conditional_escaped_and_hosted_swiftui(self):
        source = """#if canImport(SwiftUI)
import `SwiftUI`
let host: UIHostingController<Content>
#endif
// #if canImport(SwiftUI)
import SwiftUIHelpers
"""
        self.assertEqual(list(lint.appkit_violations(source)), [
            (1, "canImport(SwiftUI)"),
            (2, "import `SwiftUI`"),
            (3, "UIHostingController"),
        ])

    def test_imports_across_swift_comments(self):
        source = """// import SwiftUI
import /* native */ SwiftUI
@_exported import /* outer
  /* nested */ end */ SwiftUI
import // reason
    SwiftUI
import struct /* c */ SwiftUI.Text
/* NSHostingView */ import AppKit
let view: NSHostingController<Content>
"""
        self.assertEqual(list(lint.appkit_violations(source)), [
            (2, "import SwiftUI"),
            (3, "import SwiftUI"),
            (5, "import SwiftUI"),
            (7, "import struct SwiftUI.Text"),
            (9, "NSHostingController"),
        ])

    def test_comment_delimiters_in_strings_do_not_hide_code(self):
        literals = r'''let url = "https://example.org/*"
let escaped = "\" /*"
let raw = ##"a " /*"##
let multiline = """
// /* " */
"""
let nested = "value: \(format("/*"))"'''
        self.assertEqual(lint.mask_swift_comments(literals), literals)
        source = literals + "\nimport/**/SwiftUI\nlet host: NSHostingView<Content>\n"
        self.assertEqual(list(lint.appkit_violations(source)), [
            (8, "import SwiftUI"), (9, "NSHostingView")
        ])
