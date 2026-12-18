import Foundation
import FreefallCore
import Testing
@testable import FreefallApp

/// The popover's cost line under Recent, and the cost History keeps with each
/// task. The brain prices the turns and sends `cost` and `today` on the
/// task.updated that ends a task.
@Suite struct TaskCostTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func finished(_ cost: TaskCost?) -> TaskRecord {
        var t = TaskRecord(id: "1", title: "Search", state: "done", started: now, mode: "background")
        t.cost = cost
        return t
    }

    @Test func thePopoverSaysTheLastTaskAndToday() {
        let today = SpendToday(cost: DayCost(usd: 0.04, tasks: 12), received: now)
        let line = PopoverView.costLine(recent: [finished(TaskCost(usd: 0.001))], today: today, now: now)
        #expect(line == "Last task: $0.001. Today: $0.04.")
    }

    @Test func aModelOnThisMacIsFreeAndAnUnknownPriceIsTokens() {
        let today = SpendToday(cost: DayCost(usd: 0, tasks: 1, unpricedTokens: 320), received: now)
        #expect(PopoverView.costLine(recent: [finished(TaskCost(usd: 0, local: true))], today: nil, now: now)
                == "Last task: free, on this Mac.")
        #expect(PopoverView.costLine(recent: [finished(TaskCost(usd: nil, tokensIn: 300, tokensOut: 20))], today: today, now: now)
                == "Last task: 300 tokens in, 20 out, no known price. Today: 320 tokens with no known price.")
    }

    @Test func yesterdaysTotalIsNotShownAsToday() {
        let old = SpendToday(cost: DayCost(usd: 0.5, tasks: 3), received: now.addingTimeInterval(-86_400 * 2))
        #expect(PopoverView.costLine(recent: [finished(TaskCost(usd: 0.002))], today: old, now: now) == "Last task: $0.002.")
        #expect(PopoverView.costLine(recent: [finished(nil)], today: old, now: now) == nil)
    }

    @Test func aTaskThatCalledNoModelSaysOnlyToday() {
        let today = SpendToday(cost: DayCost(usd: 0.04, tasks: 12), received: now)
        #expect(PopoverView.costLine(recent: [finished(nil)], today: today, now: now) == "Today: $0.04.")
        #expect(PopoverView.costLine(recent: [], today: nil, now: now) == nil)
    }

    @Test func historyKeepsEachTasksCost() {
        var tasks: [TaskRecord] = []
        TaskBook.update(TaskUpdated(taskID: "1", state: "active", title: "Search"), session: "s", mode: "background", in: &tasks, now: now)
        #expect(tasks[0].cost == nil)
        let done = TaskUpdated(taskID: "1", state: "done", title: "Search", cost: TaskCost(usd: 0.00094, tokensIn: 4400),
                               today: DayCost(usd: 0.04, tasks: 12))
        TaskBook.update(done, session: "s", mode: "background", in: &tasks, now: now)
        #expect(tasks[0].cost?.usd == 0.00094)
        #expect(HistoryView.costText(tasks[0]) == "Cost: $0.00094")
        #expect(HistoryView.costText(finished(TaskCost(usd: 0, local: true))) == "Cost: free, on this Mac")
        #expect(HistoryView.costText(finished(nil)) == nil)
        // A record saved before costs were sent still loads.
        let old = #"[{"id":"a","title":"T","state":"done","started":0,"mode":"guide","notes":[],"steps":[]}]"#
        let loaded = try? JSONDecoder().decode([TaskRecord].self, from: Data(old.utf8))
        #expect(loaded?.first?.cost == nil && loaded?.count == 1)
    }

    @Test func todayComesFromTheLatestUpdateThatHasIt() {
        let t = TaskUpdated(taskID: "1", state: "done", title: "S", today: DayCost(usd: 0.04, tasks: 12))
        #expect(SpendToday.from(t, now: now) == SpendToday(cost: DayCost(usd: 0.04, tasks: 12), received: now))
        #expect(SpendToday.from(TaskUpdated(taskID: "1", state: "done", title: "S"), now: now) == nil)
    }
}
