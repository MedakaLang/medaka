#!/usr/bin/env python3
"""Fail-capability tests for the constant-time IR bridge canonicalizer."""

import subprocess
import unittest
from pathlib import Path

CANONICALIZER = Path(__file__).with_name("ct_ir_canonical.awk")

NATIVE_FOO = """define internal tailcc i64 @mdk.user.666f6f(i64 %a, double %b, ptr %c, i64 %d) {
entry:
  ret i64 %a
}
"""
NATIVE_BAR = NATIVE_FOO.replace("mdk.user.666f6f", "mdk.user.626172")
BRIDGE = """define internal i64 @mdk.nativebridge.abc(ptr %callee, i64 %a, double %b, ptr %c, i64 %d) noinline {
entry:
  %result = call i64 %callee(i64 %a, double %b, ptr %c, i64 %d)
  ret i64 %result
}
"""
CALL_FOO = """  %x = call i64 @mdk.nativebridge.abc(ptr @mdk.user.666f6f, i64 11, double 0x3FF0000000000000, ptr getelementptr ([2 x i64], ptr @table, i64 0, i64 1), i64 22)
"""
CALL_BAR = CALL_FOO.replace("%x =", "%y =").replace("mdk.user.666f6f", "mdk.user.626172")


def program(*calls):
    return NATIVE_FOO + NATIVE_BAR + BRIDGE + "define i64 @caller() {\nentry:\n" + "".join(calls) + "  ret i64 0\n}\n"


def canonicalize(source):
    return subprocess.run(
        ["awk", "-f", str(CANONICALIZER)],
        input=source,
        text=True,
        capture_output=True,
        check=False,
    )


class BridgeCanonicalization(unittest.TestCase):
    def rejected(self, source):
        result = canonicalize(source)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("ct_ir_canonical:", result.stderr)

    def test_mixed_signature_and_nested_constants_preserve_target_identity(self):
        result = canonicalize(program(CALL_FOO, CALL_BAR))
        self.assertEqual(result.returncode, 0, result.stderr)
        operands = "i64 11, double 0x3FF0000000000000, ptr getelementptr ([2 x i64], ptr @table, i64 0, i64 1), i64 22)"
        self.assertIn("%x = call i64 @mdk_foo(" + operands, result.stdout)
        self.assertIn("%y = call i64 @mdk_bar(" + operands, result.stdout)
        self.assertNotIn("call i64 @mdk.nativebridge.abc", result.stdout)

    def test_swapped_same_type_forwarding_is_rejected(self):
        mutated = BRIDGE.replace(
            "call i64 %callee(i64 %a, double %b, ptr %c, i64 %d)",
            "call i64 %callee(i64 %d, double %b, ptr %c, i64 %a)",
        )
        self.rejected(program(CALL_FOO).replace(BRIDGE, mutated))

    def test_extra_bridge_instruction_is_rejected(self):
        mutated = BRIDGE.replace("entry:\n", "entry:\n  %extra = add i64 %a, 1\n")
        self.rejected(program(CALL_FOO).replace(BRIDGE, mutated))

    def test_missing_and_duplicate_definitions_are_rejected(self):
        self.rejected(program(CALL_FOO).replace(BRIDGE, ""))
        self.rejected(program(CALL_FOO).replace(BRIDGE, BRIDGE + BRIDGE))

    def test_dynamic_target_and_bridge_address_taking_are_rejected(self):
        dynamic = CALL_FOO.replace("ptr @mdk.user.666f6f", "ptr %dynamic")
        self.rejected(program(dynamic))
        self.rejected(program("  %p = ptrtoint ptr @mdk.nativebridge.abc to i64\n"))

    def test_target_and_call_signatures_must_match_bridge(self):
        wrong_target = NATIVE_FOO.replace("double %b", "i64 %b")
        self.rejected(program(CALL_FOO).replace(NATIVE_FOO, wrong_target))
        wrong_operand = CALL_FOO.replace("double 0x3FF0000000000000", "i64 1")
        self.rejected(program(wrong_operand))
        wrong_return = CALL_FOO.replace("call i64 @", "call double @")
        self.rejected(program(wrong_return))

    def test_fastcc_definitions_and_calls_read_as_plain_ones(self):
        helper = "define internal fastcc i64 @mdk.user.626172(i64 %a) {\nentry:\n  ret i64 %a\n}\n"
        calls = (
            "  %p = call fastcc i64 @mdk.user.626172(i64 1)\n"
            "  %q = notail call fastcc i64 @mdk.user.626172(i64 2)\n"
            "  %r = tail call fastcc i64 @mdk.user.626172(i64 3)\n"
            "  %s = musttail call fastcc i64 @mdk.user.626172(i64 4)\n"
        )
        source = helper + "define i64 @caller() {\nentry:\n" + calls + "  ret i64 0\n}\n"
        result = canonicalize(source)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("define i64 @mdk_bar(i64 %a) {", result.stdout)
        for register, operand in (("%p", 1), ("%q", 2), ("%r", 3), ("%s", 4)):
            self.assertIn(f"  {register} = call i64 @mdk_bar(i64 {operand})\n", result.stdout)
        self.assertNotIn("fastcc", result.stdout)

    def test_fastcc_function_is_not_a_bridge_target(self):
        fastcc_target = NATIVE_FOO.replace("define internal tailcc", "define internal fastcc")
        self.rejected(program(CALL_FOO).replace(NATIVE_FOO, fastcc_target))


if __name__ == "__main__":
    unittest.main()
