import Foundation
import Testing
@testable import FreefallCore

/// What a task cost, in words. The brain prices it (src/freefall/pricing.py);
/// the app only says it: dollars when the price is known, token counts when
/// it is not, and free for a model on this Mac.
@Suite struct CostTextTests {
    /// The same cases as tests/test_pricing.py, so the app and the brain's
    /// scorecard write an amount the same way.
    @Test(arguments: [
        (0.0, "$0"), (0.001, "$0.001"), (0.00123, "$0.0012"), (0.0000004, "$0.0000004"),
        (0.04, "$0.04"), (0.043, "$0.043"), (0.1, "$0.10"), (0.999, "$1.00"),
        (1.234, "$1.23"), (12.5, "$12.50"), (1e-12, "under $0.00000001"),
    ])
    func subCentAmountsKeepTwoSignificantDigits(usd: Double, text: String) {
        #expect(CostText.dollars(usd) == text)
    }

    @Test func aPricedTaskIsDollars() {
        #expect(CostText.task(TaskCost(usd: 0.00094, tokensIn: 4400, tokensOut: 205)) == "$0.00094")
    }

    @Test func aModelOnThisMacIsFree() {
        #expect(CostText.task(TaskCost(usd: 0, local: true, tokensIn: 9000, tokensOut: 90)) == "free, on this Mac")
    }

    @Test func aModelWithNoPriceShowsTokensNeverDollars() {
        let text = CostText.task(TaskCost(usd: nil, tokensIn: 300, tokensOut: 20, tokensCached: 1200))
        #expect(text == "1,500 tokens in, 20 out, no known price")
        #expect(!text.contains("$"))
    }

    @Test func todayAddsWhatHasNoPrice() {
        #expect(CostText.today(DayCost(usd: 0.04, tasks: 12)) == "$0.04")
        #expect(CostText.today(DayCost(usd: 0.04, tasks: 12, unpricedTokens: 3400)) == "$0.04 and 3,400 tokens with no known price")
        #expect(CostText.today(DayCost(usd: 0, tasks: 2, unpricedTokens: 640)) == "640 tokens with no known price")
        #expect(CostText.today(DayCost(usd: 0, tasks: 2)) == "$0")
    }

    @Test func aTaskUpdateCarriesItsCostAndToday() throws {
        let env = try Envelope.decode(#"""
        {"type":"task.updated","id":"e","ts":1,"data":{"task_id":3,"state":"done","title":"Search",
         "cost":{"usd":0.00094,"local":false,"tokens_in":4400,"tokens_out":205,"tokens_cached":3900,"tokens_stored":3900},
         "today":{"usd":0.04,"tasks":12,"unpriced_tokens":0}}}
        """#)
        let t = try env.payload(TaskUpdated.self)
        #expect(t.cost == TaskCost(usd: 0.00094, tokensIn: 4400, tokensOut: 205, tokensCached: 3900, tokensStored: 3900))
        #expect(t.today == DayCost(usd: 0.04, tasks: 12))
        let unknown = try Envelope.decode(#"{"type":"task.updated","id":"e","ts":1,"data":{"task_id":3,"state":"done","title":"S","cost":{"usd":null,"local":false,"tokens_in":3,"tokens_out":1,"tokens_cached":0,"tokens_stored":0}}}"#)
        #expect(try unknown.payload(TaskUpdated.self).cost?.usd == nil)
        let old = try Envelope.decode(#"{"type":"task.updated","id":"e","ts":1,"data":{"task_id":3,"state":"done","title":"S"}}"#)
        #expect(try old.payload(TaskUpdated.self).cost == nil)
    }
}
