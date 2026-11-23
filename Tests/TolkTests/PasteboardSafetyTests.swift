import AppKit
import Testing
import TolkTestSupport
@testable import Tolk

@MainActor @Suite(.serialized) struct PasteboardSafetyTests {
    @Test func successfulPasteRestoresEveryOriginalClipboardType() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original clipboard", forType: .string)
        let richText = Data(#"{\rtf1 Original clipboard}"#.utf8)
        board.setData(richText, forType: .rtf)
        var postedText: String?
        let pasted = await SelectionService.paste("Correction", on: board, whenCurrent: { true }, post: {
            postedText = board.string(forType: .string)
            return true
        })
        #expect(pasted)
        #expect(postedText == "Correction")
        #expect(board.string(forType: .string) == "Original clipboard")
        #expect(board.data(forType: .rtf) == richText)
    }

    @Test func aNewClipboardWriteIsNotOverwrittenByRestoration() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original clipboard", forType: .string)
        let pasted = await SelectionService.paste("Correction", on: board, whenCurrent: { true }, post: {
            board.clearContents()
            board.setString("The user's newer copy", forType: .string)
            return true
        })
        #expect(pasted)
        #expect(board.string(forType: .string) == "The user's newer copy")
    }

    @Test(arguments: [false, true])
    func staleTargetsAndFailedPostsNeverLeaveReplacementOnClipboard(failedPost: Bool) async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original clipboard", forType: .string)
        var checks = 0
        var posts = 0
        let pasted = await SelectionService.paste("Correction", on: board, whenCurrent: {
            checks += 1
            return failedPost || checks == 1
        }, post: { posts += 1; return false })
        #expect(!pasted)
        #expect(board.string(forType: .string) == "Original clipboard")
        #expect(posts == (failedPost ? 1 : 0))
    }

    @Test func cancellingAfterPostingDoesNotRestoreClipboardBeforeTheTargetCanReadIt() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original clipboard", forType: .string)
        let clock = ContinuousClock()
        var postedAt: ContinuousClock.Instant?
        let task = Task {
            await SelectionService.paste("Correction", on: board, whenCurrent: { true }, post: {
                postedAt = clock.now
                return true
            })
        }
        try #require(await eventually { postedAt != nil })
        try #require(board.string(forType: .string) == "Correction")
        task.cancel()
        #expect(await task.value)
        #expect(try #require(postedAt).duration(to: clock.now) >= .milliseconds(390))
        #expect(board.string(forType: .string) == "Original clipboard")
    }

    @Test func copyingAndPastingCannotObserveEachOthersTemporaryWrites() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original clipboard", forType: .string)
        var copyPosted = false
        let copy = Task {
            await SelectionService.copy(on: board, post: {
                board.clearContents()
                board.setString("Selected text", forType: .string)
                copyPosted = true
                return true
            })
        }
        try #require(await eventually { copyPosted })
        var pastedText: String?
        let paste = Task {
            await SelectionService.paste("Correction", on: board, whenCurrent: { true }, post: {
                pastedText = board.string(forType: .string)
                return true
            })
        }
        #expect(await copy.value == "Selected text")
        #expect(await paste.value)
        #expect(pastedText == "Correction")
        #expect(board.string(forType: .string) == "Original clipboard")
    }

    @Test func aUserWriteDuringCopyReadingSurvivesRestoration() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original clipboard", forType: .string)
        let copied = await SelectionService.copy(on: board, post: {
            board.clearContents()
            board.setString("Selected text", forType: .string)
            return true
        }, read: { board in
            let selected = board.string(forType: .string)
            board.clearContents()
            board.setString("The user's newer copy", forType: .string)
            return selected
        })
        #expect(copied == "Selected text")
        #expect(board.string(forType: .string) == "The user's newer copy")
    }

    @Test func cancellingACopyStillWaitsForThePostedCopyAndRestoresItsClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original clipboard", forType: .string)
        var writer: Task<Void, Never>?
        let copy = Task {
            await SelectionService.copy(on: board, post: {
                writer = Task {
                    try? await Task.sleep(for: .milliseconds(80))
                    board.clearContents()
                    board.setString("Selected text", forType: .string)
                }
                return true
            })
        }
        try #require(await eventually { writer != nil })
        try #require(board.string(forType: .string) == "Original clipboard")
        copy.cancel()
        let result = await copy.value
        await writer?.value
        #expect(result == "Selected text")
        #expect(board.string(forType: .string) == "Original clipboard")
    }

    @Test func doubleCopyReadingCannotReadATemporaryPasteValue() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original clipboard", forType: .string)
        var posted = false
        let paste = Task {
            await SelectionService.paste("Temporary correction", on: board, whenCurrent: { true }, post: { posted = true; return true })
        }
        try #require(await eventually { posted })
        #expect(await SelectionService.copiedText(on: board) == "Original clipboard")
        #expect(await paste.value)
    }

    @Test func cancellingDuringTheFinalTargetCheckCannotPostAPaste() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original clipboard", forType: .string)
        var checks = 0
        var posted = false
        var task: Task<Bool, Never>?
        task = Task {
            await SelectionService.paste("Correction", on: board, whenCurrent: {
                checks += 1
                if checks == 2 { task?.cancel() }
                return true
            }, post: { posted = true; return true })
        }
        #expect(await task?.value == false)
        #expect(!posted)
        #expect(board.string(forType: .string) == "Original clipboard")
    }

    @Test func aCancelledQueuedPasteNeverMutatesTheNextClipboard() async throws {
        let firstBoard = NSPasteboard.withUniqueName(), secondBoard = NSPasteboard.withUniqueName()
        defer { firstBoard.releaseGlobally(); secondBoard.releaseGlobally() }
        firstBoard.setString("First clipboard", forType: .string)
        secondBoard.setString("Second clipboard", forType: .string)
        let secondVersion = secondBoard.changeCount
        var firstPosted = false
        let first = Task {
            await SelectionService.paste("First correction", on: firstBoard, whenCurrent: { true }, post: { firstPosted = true; return true })
        }
        try #require(await eventually { firstPosted })
        var queued = false
        let second = Task {
            queued = true
            return await SelectionService.paste("Second correction", on: secondBoard, whenCurrent: { true }, post: { true })
        }
        try #require(await eventually { queued })
        second.cancel()
        #expect(await first.value)
        #expect(!(await second.value))
        #expect(secondBoard.changeCount == secondVersion)
        #expect(secondBoard.string(forType: .string) == "Second clipboard")
    }
}
