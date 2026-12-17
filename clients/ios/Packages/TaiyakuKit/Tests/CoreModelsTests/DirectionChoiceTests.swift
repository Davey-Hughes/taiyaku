import Foundation
import Testing
@testable import CoreModels

@Suite("DirectionChoiceTests")
struct DirectionChoiceTests {
    @Test func directionInheritance() {
        let series = DirectionTarget.series(42)

        let noLibraries = DirectionContext(target: series, libraries: [])
        let emptyChoice = noLibraries.resolve(global: .rtl, choices: [:])
        #expect(emptyChoice.override == nil)
        #expect(emptyChoice.inherited == .rtl)
        #expect(emptyChoice.effective == .rtl)

        let twoLibraries = DirectionContext(target: series, libraries: [.library(1), .library(2)])

        let oneConfigured = twoLibraries.resolve(
            global: .rtl,
            choices: [.library(1): .ltr]
        )
        #expect(oneConfigured.override == nil)
        #expect(oneConfigured.inherited == .ltr)
        #expect(oneConfigured.effective == .ltr)

        let agreed = twoLibraries.resolve(
            global: .rtl,
            choices: [.library(1): .ltr, .library(2): .ltr]
        )
        #expect(agreed.override == nil)
        #expect(agreed.inherited == .ltr)
        #expect(agreed.effective == .ltr)

        let conflictRTLGlobal = twoLibraries.resolve(
            global: .rtl,
            choices: [.library(1): .rtl, .library(2): .ltr]
        )
        #expect(conflictRTLGlobal.override == nil)
        #expect(conflictRTLGlobal.inherited == .rtl)
        #expect(conflictRTLGlobal.effective == .rtl)

        let conflictLTRGlobal = twoLibraries.resolve(
            global: .ltr,
            choices: [.library(1): .rtl, .library(2): .ltr]
        )
        #expect(conflictLTRGlobal.override == nil)
        #expect(conflictLTRGlobal.inherited == .ltr)
        #expect(conflictLTRGlobal.effective == .ltr)

        let unrelatedChoices: [DirectionTarget: ReadingDirection] = [
            .global: .ltr,
            .library(99): .ltr,
            .series(99): .ltr,
            .work(slug: "other"): .ltr,
            .localSource: .ltr,
            .localSeries("other-series"): .ltr,
            .localTitle("other-title"): .ltr,
        ]
        let ignoredUnrelated = DirectionContext(target: series, libraries: [.library(1)]).resolve(
            global: .rtl,
            choices: unrelatedChoices
        )
        #expect(ignoredUnrelated.override == nil)
        #expect(ignoredUnrelated.inherited == .rtl)
        #expect(ignoredUnrelated.effective == .rtl)

        let localContext = DirectionContext(
            target: .localSeries("opds-series"),
            libraries: [.localSource]
        )
        let localInherited = localContext.resolve(
            global: .rtl,
            choices: [.localSource: .ltr]
        )
        #expect(localInherited.override == nil)
        #expect(localInherited.inherited == .ltr)
        #expect(localInherited.effective == .ltr)
    }

    @Test func directionPinSurvivesParentChange() {
        let context = DirectionContext(target: .series(7), libraries: [.library(1)])
        var choices: [DirectionTarget: ReadingDirection] = [
            .library(1): .rtl,
            .series(7): .rtl,
        ]

        let initial = context.resolve(global: .rtl, choices: choices)
        #expect(initial.override == .rtl)
        #expect(initial.inherited == .rtl)
        #expect(initial.effective == .rtl)

        choices[.library(1)] = .ltr
        let afterLibraryChange = context.resolve(global: .rtl, choices: choices)
        #expect(afterLibraryChange.override == .rtl)
        #expect(afterLibraryChange.inherited == .ltr)
        #expect(afterLibraryChange.effective == .rtl)

        choices.removeValue(forKey: .series(7))
        let afterClear = context.resolve(global: .rtl, choices: choices)
        #expect(afterClear.override == nil)
        #expect(afterClear.inherited == .ltr)
        #expect(afterClear.effective == .ltr)

        let standaloneContext = DirectionContext(target: .work(slug: "one-shot"), libraries: [])
        var standaloneChoices: [DirectionTarget: ReadingDirection] = [
            .work(slug: "one-shot"): .rtl,
        ]
        let pinnedOnGlobal = standaloneContext.resolve(global: .ltr, choices: standaloneChoices)
        #expect(pinnedOnGlobal.override == .rtl)
        #expect(pinnedOnGlobal.inherited == .ltr)
        #expect(pinnedOnGlobal.effective == .rtl)

        standaloneChoices.removeValue(forKey: .work(slug: "one-shot"))
        let clearedStandalone = standaloneContext.resolve(global: .ltr, choices: standaloneChoices)
        #expect(clearedStandalone.override == nil)
        #expect(clearedStandalone.inherited == .ltr)
        #expect(clearedStandalone.effective == .ltr)
    }

    @Test func directionUnknownTargetHasNoStoredOverride() {
        let unknownWithLocal = DirectionContext(target: nil, libraries: [.localSource])
        let localResult = unknownWithLocal.resolve(
            global: .rtl,
            choices: [
                .localSource: .ltr,
                .localSeries("series-a"): .rtl,
                .localTitle("title-a"): .rtl,
                .series(1): .rtl,
                .work(slug: "one-shot"): .rtl,
            ]
        )
        #expect(localResult.override == nil)
        #expect(localResult.inherited == .ltr)
        #expect(localResult.effective == .ltr)

        let unknownWithoutLibraries = DirectionContext(target: nil, libraries: [])
        let fallbackResult = unknownWithoutLibraries.resolve(
            global: .rtl,
            choices: [
                .library(1): .ltr,
                .series(1): .ltr,
            ]
        )
        #expect(fallbackResult.override == nil)
        #expect(fallbackResult.inherited == .rtl)
        #expect(fallbackResult.effective == .rtl)
    }

    @Test func directionValueTypesRoundTripCodableHashableAndSendable() throws {
        func requireSendable<T: Sendable>(_: T.Type) {}
        requireSendable(DirectionTarget.self)
        requireSendable(DirectionContext.self)
        requireSendable(DirectionChoice.self)

        let targets: [DirectionTarget] = [
            .global,
            .library(3),
            .series(3),
            .work(slug: "one-shot"),
            .localSource,
            .localSeries("series-id"),
            .localTitle("title-id"),
        ]
        #expect(Set(targets).count == targets.count)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for target in targets {
            let encoded = try encoder.encode(target)
            let decoded = try decoder.decode(DirectionTarget.self, from: encoded)
            #expect(decoded == target)
        }

        let context = DirectionContext(
            target: .series(42),
            libraries: [.library(1), .library(2)]
        )
        let encodedContext = try encoder.encode(context)
        let decodedContext = try decoder.decode(DirectionContext.self, from: encodedContext)
        #expect(decodedContext == context)

        let pinnedChoice = DirectionChoice(override: .rtl, inherited: .ltr)
        let encodedPinned = try encoder.encode(pinnedChoice)
        let decodedPinned = try decoder.decode(DirectionChoice.self, from: encodedPinned)
        #expect(decodedPinned == pinnedChoice)
        #expect(decodedPinned.effective == .rtl)

        let inheritedChoice = DirectionChoice(override: nil, inherited: .ltr)
        let encodedInherited = try encoder.encode(inheritedChoice)
        let decodedInherited = try decoder.decode(DirectionChoice.self, from: encodedInherited)
        #expect(decodedInherited == inheritedChoice)
        #expect(decodedInherited.effective == .ltr)

        #expect(DirectionTarget.series(3).isItemTarget == true)
        #expect(DirectionTarget.work(slug: "one-shot").isItemTarget == true)
        #expect(DirectionTarget.localSeries("series-id").isItemTarget == true)
        #expect(DirectionTarget.localTitle("title-id").isItemTarget == true)
        #expect(DirectionTarget.global.isItemTarget == false)
        #expect(DirectionTarget.library(3).isItemTarget == false)
        #expect(DirectionTarget.localSource.isItemTarget == false)
    }
}
