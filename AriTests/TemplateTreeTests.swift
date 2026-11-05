//
//  TemplateTreeTests.swift
//  AriTests
//
//  The template confirmation dialog is an interactive tree: each `{a,b}`
//  section is a group of options, an option's body can hold further groups,
//  and switching an option off removes its subtree. These pin the arithmetic
//  the dialog shows and the equivalence with the parser that actually runs
//  templates.
//

import XCTest
@testable import Ari

final class TemplateTreeTests: XCTestCase {

    private func tree(_ template: String) -> TemplateTree { TemplateTree.parse(template) }

    // MARK: - Same prompts as the parser, with nothing switched off

    func testTreeYieldsExactlyTheParsersPermutations() throws {
        let templates = [
            "a {x,y,z}",
            "{a,b}{1,2}",
            "{red {big,small} car,blue truck} ride",
            "{a, b ,c}",
            "no template here",
            #"escaped \{ brace and {p,q}"#,
            #"{a\,b,c}"#,
            "{{a,b},{c,d}}",
            "{a,{b,{c,d}}} end",
            "unmatched { brace {x,y}",
        ]
        for template in templates {
            let expected = try PromptTemplateParser.generatePermutations(template)
            let actual = tree(template).permutations()
            XCTAssertEqual(actual, expected, "tree and parser disagree for: \(template)")
            XCTAssertEqual(tree(template).count(), expected.count, "count wrong for: \(template)")
        }
    }

    // MARK: - Counting as options toggle

    func testSwitchingAnOptionOffShrinksTheCount() {
        let t = tree("{a,b,c} {1,2}")
        XCTAssertEqual(t.count(), 6)
        XCTAssertEqual(t.count(disabled: ["r.g0.o1"]), 4, "b off: 2 × 2")
        XCTAssertEqual(t.count(disabled: ["r.g0.o1", "r.g1.o0"]), 2, "b and 1 off: 2 × 1")
    }

    func testSwitchingItBackOnRestoresTheCount() {
        let t = tree("{a,b,c}")
        var off: Set<String> = ["r.g0.o0"]
        XCTAssertEqual(t.count(disabled: off), 2)
        off.remove("r.g0.o0")
        XCTAssertEqual(t.count(disabled: off), 3)
    }

    func testANestedGroupsCountRidesOnItsParentOption() {
        // red {big,small} car → 2 prompts, blue truck → 1.   Sum = 3.
        let t = tree("{red {big,small} car,blue truck}")
        XCTAssertEqual(t.count(), 3)
        // Turn the parent "red" option off: its whole subtree goes with it.
        XCTAssertEqual(t.count(disabled: ["r.g0.o0"]), 1)
        // Turn one nested choice off instead: only that branch shrinks.
        XCTAssertEqual(t.count(disabled: ["r.g0.o0.g0.o1"]), 2)
    }

    func testTurningOffEveryChoiceInASectionLeavesNothing() {
        let t = tree("pick {a,b} now")
        XCTAssertEqual(t.count(disabled: ["r.g0.o0", "r.g0.o1"]), 0)
        XCTAssertEqual(t.permutations(disabled: ["r.g0.o0", "r.g0.o1"]), [],
                       "an emptied section means nothing can run — the dialog disables Execute")
    }

    func testAnEmptiedNestedSectionKillsOnlyItsParentOption() {
        // red {big,small} car: empty the nested section and "red" yields
        // nothing, but "blue truck" is unaffected.
        let t = tree("{red {big,small} car,blue truck}")
        let off: Set<String> = ["r.g0.o0.g0.o0", "r.g0.o0.g0.o1"]
        XCTAssertEqual(t.count(disabled: off), 1)
        XCTAssertEqual(t.permutations(disabled: off), ["blue truck"])
    }

    func testGeneratedPromptsMatchTheCountAndSkipDisabledOptions() {
        let t = tree("a {x,y,z} b")
        let off: Set<String> = ["r.g0.o1"]
        XCTAssertEqual(t.permutations(disabled: off), ["a x b", "a z b"])
        XCTAssertEqual(t.permutations(disabled: off).count, t.count(disabled: off))
    }

    func testTheCountSaturatesInsteadOfTrapping() {
        let template = (0..<70).map { _ in "{a,b}" }.joined()   // 2^70
        XCTAssertEqual(tree(template).count(), Int.max)
    }

    func testPermutationsStopAtTheLimit() {
        let t = tree("{a,b,c,d}{1,2,3,4}")
        XCTAssertEqual(t.permutations(limit: 5).count, 5)
    }

    // MARK: - What the dialog draws

    func testRowsAreAnIndentedTreeInTemplateOrder() {
        let t = tree("{red {big,small} car,blue truck}")
        let rows = t.rows()
        // group · red · [group · big · small] · blue
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2, 3, 3, 1])
        XCTAssertEqual(rows.map(\.id), [
            "r.g0", "r.g0.o0", "r.g0.o0.g0", "r.g0.o0.g0.o0", "r.g0.o0.g0.o1", "r.g0.o1",
        ])
        guard case .option(let text, _, _, let count) = rows[1].kind else {
            return XCTFail("row 1 should be the 'red' option")
        }
        XCTAssertEqual(text, "red … car", "a nested section shows as … in its parent's text")
        XCTAssertEqual(count, 2)
    }

    func testRowsUnderAnOptionThatIsOffAreMarkedUnreachable() {
        let t = tree("{red {big,small} car,blue truck}")
        let rows = t.rows(disabled: ["r.g0.o0"])
        func reachable(_ id: String) -> Bool? {
            guard let row = rows.first(where: { $0.id == id }),
                  case .option(_, _, let reachable, _) = row.kind else { return nil }
            return reachable
        }
        XCTAssertEqual(reachable("r.g0.o0"), true, "the switched-off option itself is still a live control")
        XCTAssertEqual(reachable("r.g0.o0.g0.o0"), false, "its children can't matter while it is off")
        XCTAssertEqual(reachable("r.g0.o1"), true)
    }

    func testAGroupRowReportsHowManyOptionsAreOn() {
        let t = tree("{a,b,c}")
        guard case .group(let enabled, let total, let count) = t.rows(disabled: ["r.g0.o2"])[0].kind else {
            return XCTFail("first row should be the group")
        }
        XCTAssertEqual(enabled, 2)
        XCTAssertEqual(total, 3)
        XCTAssertEqual(count, 2)
    }

    func testAnEmptyOptionIsLabelledRatherThanBlank() {
        let t = tree("x{a,}")   // second option is the empty string
        guard case .option(let text, _, _, _) = t.rows()[2].kind else {
            return XCTFail("expected an option row")
        }
        XCTAssertEqual(text, "(empty)")
    }

    func testAPlainPromptHasNoRows() {
        XCTAssertTrue(tree("just words").rows().isEmpty)
    }

    func testEveryOptionHasAUniqueID() {
        let ids = tree("{a,{b,c}}{d,e}").allOptionIDs
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(ids.count, 6)
    }

    // MARK: - The dialog's own count

    func testTheDialogCountsFromTheTreeNotTheOpeningCount() {
        let t = tree("{a,b,c}")
        let view = TemplateConfirmDialogView(
            permutationCount: 3, repeatCount: 2, tree: t, onConfirm: {}, onCancel: {})
        XCTAssertEqual(view.effectivePermutationCount, 3)
        XCTAssertEqual(view.totalRuns, 6)
    }
}
