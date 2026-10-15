import Foundation
import Testing

@testable import PreviewDaemon
import PreviewWire

@Suite("Session history")
struct SessionHistoryTests {
    @Test func idsGrowFromOneAndInfosListOldestFirst() async {
        let history = SessionHistory()
        await history.add(title: "first", path: .first, trigger: "first", jpeg: Data([1, 2, 3]))
        await history.add(title: "edit", path: .rebuilt, trigger: "edit", jpeg: Data([4]))
        let infos = await history.infos()
        #expect(infos.map(\.id) == [1, 2])
        #expect(infos.map(\.title) == ["first", "edit"])
        #expect(infos.map(\.bytes) == [3, 1])
        #expect(infos[1].path == .rebuilt)
        #expect(infos[1].trigger == "edit")
    }

    @Test func oldestShotsLeaveWhenThereAreTooMany() async {
        let history = SessionHistory(maximumShots: 3)
        for index in 1...5 {
            await history.add(title: "\(index)", path: nil, trigger: "edit", jpeg: Data([UInt8(index)]))
        }
        #expect(await history.infos().map(\.id) == [3, 4, 5])
        #expect(await history.shot(1) == nil)
        #expect(await history.shot(3)?.jpeg == Data([3]))
    }

    @Test func oldestShotsLeaveWhenTheyWeighTooMuch() async {
        let history = SessionHistory(maximumShots: 40, maximumBytes: 100)
        for index in 1...5 {
            await history.add(title: "\(index)", path: nil, trigger: "edit", jpeg: Data(repeating: 0, count: 40))
        }
        #expect(await history.infos().map(\.id) == [4, 5])
        #expect(await history.totalBytes == 80)
    }

    @Test func theNewestShotSurvivesEvenWhenAloneOverTheCap() async {
        let history = SessionHistory(maximumShots: 40, maximumBytes: 10)
        await history.add(title: "big", path: nil, trigger: "edit", jpeg: Data(repeating: 0, count: 500))
        #expect(await history.infos().count == 1)
    }

    @Test func idsStayUniqueAfterEviction() async {
        let history = SessionHistory(maximumShots: 1)
        let a = await history.add(title: "a", path: nil, trigger: "t", jpeg: Data([1]))
        let b = await history.add(title: "b", path: nil, trigger: "t", jpeg: Data([2]))
        #expect(a.id == 1)
        #expect(b.id == 2)
        #expect(await history.shot(1) == nil)
    }

    @Test func defaultsAreFortyShotsAndTwelveMegabytes() async {
        let history = SessionHistory()
        #expect(history.maximumShots == 40)
        #expect(history.maximumBytes == 12_000_000)
    }
}
